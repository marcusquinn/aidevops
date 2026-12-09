#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#38261: ranking candidates carry no body (GH#35038). The GH#37943/#38237
# negative-cache reuse path must still survive an updatedAt bump caused only by
# runner coordination comments, and must miss on any material change.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="$TEST_ROOT"
LOGFILE="$TEST_ROOT/pulse.log"
GH_CALLS="$TEST_ROOT/gh-calls"
# shellcheck source=../pulse-dispatch-lib.sh
source "$SCRIPT_DIR/../pulse-dispatch-lib.sh"

timeout_sec() { shift; "$@"; return $?; }
ISSUE_JSON=""
COMMENTS_JSON="[]"
gh() {
	[[ "${1:-}" == api ]] || return 1
	printf '%s\n' "$2" >>"$GH_CALLS"
	case "$2" in
	repos/example/repo/issues/38261) [[ -n "$ISSUE_JSON" ]] || return 1; printf '%s\n' "$ISSUE_JSON" ;;
	repos/example/repo/issues/38261/comments*) printf '%s\n' "$COMMENTS_JSON" ;;
	*) return 1 ;;
	esac
	return 0
}

PASS=0
FAIL=0
check() {
	local name="$1"
	shift
	if "$@"; then
		PASS=$((PASS + 1))
		printf 'PASS %s\n' "$name"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL %s\n' "$name" >&2
	fi
	return 0
}

# Production ranking shape: no body, label/assignee names as strings.
candidate_at() {
	local updated="$1"
	jq -cn --arg updated "$updated" '{number: 38261, repo_slug: "example/repo",
		title: "t", updatedAt: $updated, labels: ["bug"], assignees: []}'
	return 0
}
DEFAULT_LABELS='[{"name":"bug"}]'
issue_at() {
	local updated="$1" body="${2:-spec}" labels="${3:-$DEFAULT_LABELS}"
	jq -cn --arg updated "$updated" --arg body "$body" --argjson labels "$labels" \
		'{number: 38261, updated_at: $updated, body: $body, labels: $labels, assignees: []}'
	return 0
}

OLD=2026-11-14T10:00:00Z
NEW=2026-11-14T10:05:00Z
CACHE_FILE=$(_dispatch_negative_cache_path 38261 example/repo)
OPS_COMMENTS='[{"body":"DISPATCH_CLAIM nonce=abc runner=r1 ts=2026-11-14T10:04:00Z"}]'

record_fresh() {
	rm -f "$CACHE_FILE" "$GH_CALLS"
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	ISSUE_JSON=$(issue_at "$OLD")
	_dispatch_negative_cache_record "$(candidate_at "$OLD")" terminal_blocker_circuit
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	: >"$GH_CALLS"
	ISSUE_JSON=$(issue_at "$NEW")
	COMMENTS_JSON="$OPS_COMMENTS"
	return 0
}
material_field() { cut -f8 "$CACHE_FILE"; return 0; }
revision_field() { cut -f2 "$CACHE_FILE"; return 0; }
gh_call_count() { if [[ -f "$GH_CALLS" ]]; then wc -l <"$GH_CALLS" | tr -d ' '; else printf '0'; fi; return 0; }
hits() {
	[[ "$(_dispatch_negative_cache_reason "$@" 2>/dev/null)" == terminal_blocker_circuit ]] || return 1
	return 0
}
misses() {
	if _dispatch_negative_cache_reason "$@" >/dev/null 2>&1; then return 1; fi
	return 0
}
equals() {
	local actual="$1" expected="$2"
	[[ "$actual" == "$expected" ]] || return 1
	return 0
}
prefixed() {
	local actual="$1" prefix="$2"
	[[ "$actual" == "$prefix"* ]] || return 1
	return 0
}

# 1. A body-less record sources body material from one bounded issue read.
rm -f "$GH_CALLS"
ISSUE_JSON=$(issue_at "$OLD")
_dispatch_negative_cache_record "$(candidate_at "$OLD")" terminal_blocker_circuit
check "record stores body material for a body-less candidate" prefixed "$(material_field)" body:
check "record costs exactly one issue read" equals "$(gh_call_count)" 1

# 2. Ops-only bump reuses the hint and refreshes the revision.
record_fresh
check "ops-only bump reuses the hint" hits "$(candidate_at "$NEW")"
check "reuse refreshes the cached revision" equals "$(revision_field)" "$NEW"
check "reuse costs one issue read plus one comments read" equals "$(gh_call_count)" 2

# 3. Steady state after refresh needs no API call.
: >"$GH_CALLS"
check "steady state still hits" hits "$(candidate_at "$NEW")"
check "steady state makes no API call" equals "$(gh_call_count)" 0

# 4. Material and comment changes miss.
record_fresh
COMMENTS_JSON='[{"body":"Please also cover the REST path."}]'
check "non-ops comment misses" misses "$(candidate_at "$NEW")"
record_fresh
COMMENTS_JSON='[{"body":"terminal-blocker-circuit:retry"}]'
check "standalone retry directive misses" misses "$(candidate_at "$NEW")"
record_fresh
ISSUE_JSON=$(issue_at "$NEW" spec '[{"name":"bug"},{"name":"status:blocked"}]')
check "label change misses" misses "$(candidate_at "$NEW")"
record_fresh
ISSUE_JSON=$(issue_at "$NEW" "spec v2")
check "body change misses" misses "$(candidate_at "$NEW")"
record_fresh
ISSUE_JSON=$(jq -c '.assignees = [{"login":"someone"}]' <<<"$ISSUE_JSON")
check "assignee change misses" misses "$(candidate_at "$NEW")"
record_fresh
check "snapshot_only mode misses" misses "$(candidate_at "$NEW")" "" snapshot_only
check "snapshot_only mode makes no API call" equals "$(gh_call_count)" 0
record_fresh
ISSUE_JSON=""
check "issue read failure misses" misses "$(candidate_at "$NEW")"

# 5. A record never vouches for an edit its ceremony did not evaluate.
rm -f "$CACHE_FILE"
_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
ISSUE_JSON=$(issue_at "$NEW" spec '[{"name":"bug"},{"name":"status:blocked"}]')
_dispatch_negative_cache_record "$(candidate_at "$OLD")" terminal_blocker_circuit
check "mid-ceremony edit keeps fail-closed metadata material" prefixed "$(material_field)" metadata:
_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
COMMENTS_JSON="$OPS_COMMENTS"
check "metadata material never reuses across a bump" misses "$(candidate_at "$NEW")"

# 6. A failed issue read at record time keeps metadata material.
rm -f "$CACHE_FILE"
_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
ISSUE_JSON=""
_dispatch_negative_cache_record "$(candidate_at "$OLD")" terminal_blocker_circuit
check "record falls back to metadata material when the read fails" prefixed "$(material_field)" metadata:

# 7. A ceremony's own revision bump must not destroy its exact baseline. Replay
# six rounds per ownership reason, matching the issue's repeated-refusal sample.
(
	_dispatch_pr_evidence_fingerprint() { printf 'exact-pr-head\n'; return 0; }
	_dispatch_pr_evidence_hint_valid() { local fingerprint="$3"; [[ "$fingerprint" == exact-pr-head ]]; return $?; }
	_DISPATCH_ACTIVE_WORKERS=1
	for reason in dedup_active_claim_durable_launch dedup_pr_evidence; do
		for round in 1 2 3 4 5 6; do
			rm -f "$CACHE_FILE"
			_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
			before=$(jq -c '.assignees=["owner"] | .labels=["status:in-progress"]' <<<"$(candidate_at "$OLD")")
			ISSUE_JSON=$(jq -c '.assignees=[{login:"owner"}] | .labels=[{name:"status:in-progress"}]' <<<"$(issue_at "$OLD")")
			captured=$(_dispatch_negative_cache_capture_candidate "$before")
			check "$reason round $round captures exact body" equals "$(jq -r '.body' <<<"$captured")" spec
			# The issue changes after capture, before record creation.
			ISSUE_JSON=$(jq -c --arg new "$NEW" '.updated_at=$new' <<<"$ISSUE_JSON")
			after=$(jq -c --arg new "$NEW" '.updatedAt=$new' <<<"$before")
			COMMENTS_JSON="$OPS_COMMENTS"
			_dispatch_negative_cache_record "$before" "$reason" 123
			check "$reason round $round reproduces metadata fallback" prefixed "$(material_field)" metadata:
			check "$reason round $round reproduces revision miss" misses "$after"
			_dispatch_negative_cache_record "$captured" "$reason" 123
			check "$reason round $round retains body material" prefixed "$(material_field)" body:
			stamp=$(cut -f1 "$CACHE_FILE")
			COMMENTS_JSON="$OPS_COMMENTS"
			after=$(jq -c --arg new "$NEW" '.updatedAt=$new' <<<"$before")
			check "$reason round $round reuses ops-only bump" equals "$(_dispatch_negative_cache_reason "$after")" "$reason"
			check "$reason round $round preserves TTL anchor" equals "$(cut -f1 "$CACHE_FILE")" "$stamp"
			check "$reason round $round preserves revision anchor" equals "$(cut -f9 "$CACHE_FILE")" "$OLD"
			_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
			changed=$(jq -c '.updatedAt="2026-11-14T10:06:00Z"' <<<"$after")
			ISSUE_JSON=$(jq -c '.body="revised spec" | .updated_at="2026-11-14T10:06:00Z"' <<<"$ISSUE_JSON")
			check "$reason round $round rejects material edit" misses "$changed"
			COMMENTS_JSON='[{"body":"terminal-blocker-circuit:retry"}]'
			ISSUE_JSON=$(jq -c '.body="spec"' <<<"$ISSUE_JSON")
			# Reload the restored body so only the comment can cause the miss.
			_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
			check "$reason round $round rejects actionable comment" misses "$changed"
		done
	done
	# GH#40551: a claimed-owner draft block is recorded with the owner snapshot as
	# its boundary and survives the ceremony's own ops-only revision bump. An
	# assignee without an active claim label has no ownership evidence: uncached.
	_dispatch_negative_pr_fingerprint() { printf 'draft-head\n'; return 0; }
	for round in 1 2 3 4 5 6; do
		rm -f "$CACHE_FILE"
		_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
		ISSUE_JSON=$(jq -c '.assignees=[{login:"owner"}] | .labels=[{name:"status:in-progress"}]' <<<"$(issue_at "$OLD")")
		COMMENTS_JSON="[]"
		captured=$(_dispatch_negative_cache_capture_candidate "$before")
		ISSUE_JSON=$(jq -c --arg new "$NEW" '.updated_at=$new' <<<"$ISSUE_JSON")
		COMMENTS_JSON="$OPS_COMMENTS"
		_dispatch_negative_cache_record "$captured" worker_draft_checkpoint_blocked 123
		check "claimed-owner draft round $round keeps body material" prefixed "$(material_field)" body:
		after=$(jq -c --arg new "$NEW" '.updatedAt=$new' <<<"$before")
		check "claimed-owner draft round $round reuses ops-only bump" equals "$(_dispatch_negative_cache_reason "$after")" worker_draft_checkpoint_blocked
		rm -f "$CACHE_FILE"
		_dispatch_negative_cache_record "$(jq -c '.labels=["bug"]' <<<"$captured")" worker_draft_checkpoint_blocked 123
		check "unclaimed-assignee draft round $round remains uncached" test ! -f "$CACHE_FILE"
	done
	# Capture failure never blesses a new revision or mismatched ownership.
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	check "newer revision is not captured" equals "$(_dispatch_negative_cache_capture_candidate "$before")" "$before"
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	ISSUE_JSON=$(issue_at "$OLD")
	check "mismatched metadata is not captured" equals "$(_dispatch_negative_cache_capture_candidate "$before")" "$before"
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	ISSUE_JSON=""
	check "failed capture preserves original candidate" equals "$(_dispatch_negative_cache_capture_candidate "$before")" "$before"
	printf '%d total checks including ownership replay, %d failed\n' "$PASS" "$FAIL"
	[[ "$FAIL" -eq 0 ]]
) || FAIL=$((FAIL + 1))

# Exercise the real candidate -> refusal recorder path, with only external
# ceremony/side effects replaced. This fails if capture moves after dispatch.
(
	rm -f "$CACHE_FILE"
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	_DISPATCH_ACTIVE_WORKERS=1
	before=$(jq -c --arg path "$TEST_ROOT" '.repo_path=$path | .assignees=["owner"] | .labels=["status:in-progress"]' <<<"$(candidate_at "$OLD")")
	ISSUE_JSON=$(jq -c '.assignees=[{login:"owner"}] | .labels=[{name:"status:in-progress"}]' <<<"$(issue_at "$OLD")")
	COMMENTS_JSON="$OPS_COMMENTS"
	_dispatch_prefilter_owned_candidate() { return 1; }
	_dispatch_skip_for_sealed_generation() { return 1; }
	_dispatch_skip_for_capability_cooldown() { return 1; }
	_dispatch_skip_for_footprint_defer() { return 1; }
	_dispatch_should_skip_candidate() { return 1; }
	resolve_dispatch_model_for_labels() { return 0; }
	pulse_dispatch_debug_log() { return 0; }
	_dispatch_concurrency_caps_allow() { return 0; }
	_pulse_refresh_repo() { return 0; }
	_dispatch_attempt_recency_stamp() { return 0; }
	_dispatch_release_attempt_reservations() { return 0; }
	_dispatch_record_nonzero_dispatch_result() { _DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"; return 0; }
	_dispatch_candidate_recent_lines() { printf 'DISPATCH_BLOCK_REASON reason=dedup_active_claim_durable_launch\n'; return 0; }
	_dispatch_benign_blocked_candidate_reason() { printf 'dedup_active_claim_durable_launch\n'; return 0; }
	_dispatch_with_timeout() {
		ISSUE_JSON=$(jq -c --arg new "$NEW" '.updated_at=$new' <<<"$ISSUE_JSON")
		return 1
	}
	_dispatch_process_candidate "$before" owner 1 && exit 1
	[[ "$(material_field)" == body:* ]] || exit 1
	after=$(jq -c --arg new "$NEW" '.updatedAt=$new' <<<"$before")
	[[ "$(_dispatch_negative_cache_reason "$after")" == dedup_active_claim_durable_launch ]] || exit 1
	printf 'PASS production candidate preserves its baseline through ceremony and refusal recording\n'
) || FAIL=$((FAIL + 1))

# GH#42389: terminal_blocker_session_cap_hold records body material, hits on steady state,
# refreshes across ops-only bumps, and misses on real body/comment changes.
(
	rm -f "$CACHE_FILE" "$GH_CALLS"
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	ISSUE_JSON=$(issue_at "$OLD")
	_dispatch_negative_cache_record "$(candidate_at "$OLD")" terminal_blocker_session_cap_hold
	[[ "$(material_field)" == body:* ]] || exit 1
	[[ "$(_dispatch_negative_cache_reason "$(candidate_at "$OLD")" 2>/dev/null)" == terminal_blocker_session_cap_hold ]] || exit 1
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	ISSUE_JSON=$(issue_at "$NEW")
	COMMENTS_JSON="$OPS_COMMENTS"
	[[ "$(_dispatch_negative_cache_reason "$(candidate_at "$NEW")" 2>/dev/null)" == terminal_blocker_session_cap_hold ]] || exit 1
	_DISPATCH_NEGATIVE_CACHE_SOURCE_KEY=""
	NEW2="2026-11-14T10:06:00Z"
	ISSUE_JSON=$(issue_at "$NEW2" "spec split v2")
	if _dispatch_negative_cache_reason "$(candidate_at "$NEW2")" >/dev/null 2>&1; then exit 1; fi
	printf 'PASS session-cap hold material cache: body-pinned, ops-refresh, edit-invalidated\n'
) || FAIL=$((FAIL + 1))

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
