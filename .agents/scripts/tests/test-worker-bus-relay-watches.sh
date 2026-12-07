#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Unit tests for worker-bus-relay-watches.sh closed-watch throttling,
# merged-PR settlement, and per-subscriber send-failure backoff (GH#42007).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

assert_eq() {
	local expected="$1"
	local actual="$2"
	local label="$3"
	if [[ "$expected" == "$actual" ]]; then
		PASS_COUNT=$((PASS_COUNT + 1))
		printf 'PASS: %s\n' "$label"
	else
		FAIL_COUNT=$((FAIL_COUNT + 1))
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$label" "$expected" "$actual" >&2
	fi
	return 0
}

assert_file_exists() {
	local path="$1"
	local label="$2"
	if [[ -f "$path" ]]; then
		PASS_COUNT=$((PASS_COUNT + 1))
		printf 'PASS: %s\n' "$label"
	else
		FAIL_COUNT=$((FAIL_COUNT + 1))
		printf 'FAIL: %s (missing file %s)\n' "$label" "$path" >&2
	fi
	return 0
}

assert_file_absent() {
	local path="$1"
	local label="$2"
	if [[ ! -e "$path" ]]; then
		PASS_COUNT=$((PASS_COUNT + 1))
		printf 'PASS: %s\n' "$label"
	else
		FAIL_COUNT=$((FAIL_COUNT + 1))
		printf 'FAIL: %s (unexpected path %s)\n' "$label" "$path" >&2
	fi
	return 0
}

# Source helper functions cleanly without invoking main().
RELAY_STATE_DIR="${TEST_ROOT}/state"
RELAY_MIN_INTERVAL=120
RELAY_WATCH_CLOSED_INTERVAL=3600
RELAY_WATCH_SEND_BACKOFF_BASE=300
RELAY_WATCH_SEND_BACKOFF_MAX=900
RELAY_SENDER="pulse"
RELAY_PAGE=100
LOGFILE="${TEST_ROOT}/relay.log"
mkdir -p "$RELAY_STATE_DIR"

_relay_log() {
	printf '[worker-bus-relay] %s\n' "$1" >>"$LOGFILE"
	return 0
}

# Mocked transport state for _relay_bus and _relay_get.
BUS_SEND_RC=0
BUS_SEND_ERR=""
BUS_SEND_COUNT=0
GH_GET_COUNT=0
MOCK_ISSUE_JSON=""

_relay_bus() {
	local subcmd="$1"
	shift
	case "$subcmd" in
	send)
		BUS_SEND_COUNT=$((BUS_SEND_COUNT + 1))
		if [[ "$BUS_SEND_RC" -ne 0 ]]; then
			printf '%s\n' "$BUS_SEND_ERR" >&2
			return "$BUS_SEND_RC"
		fi
		return 0
		;;
	*)
		return 0
		;;
	esac
}

_relay_get() {
	local _endpoint="$1"
	local output_file="$2"
	GH_GET_COUNT=$((GH_GET_COUNT + 1))
	printf '%s\n' "$MOCK_ISSUE_JSON" >"$output_file"
	return 0
}

# shellcheck source=../worker-bus-relay-watches.sh
source "${SCRIPT_DIR}/worker-bus-relay-watches.sh"

# 1. Closed issue watch slow-polls at RELAY_WATCH_CLOSED_INTERVAL (3600s), not 120s.
WATCHES_FILE="${TEST_ROOT}/watches.json"
DUE_FILE="${TEST_ROOT}/due.jsonl"
NOW=10000
cat >"$WATCHES_FILE" <<'EOF'
[
  {"subscriber": "ses_alpha", "key": "owner@repo@10", "repo": "owner/repo", "number": 10, "created_ms": 1000000, "fresh": false},
  {"subscriber": "ses_alpha", "key": "owner@repo@11", "repo": "owner/repo", "number": 11, "created_ms": 1000000, "fresh": false},
  {"subscriber": "ses_alpha", "key": "owner@repo@12", "repo": "owner/repo", "number": 12, "created_ms": 1000000, "fresh": false}
]
EOF

_relay_watch_write_state '{"v":1,"subscriber":"ses_alpha","key":"owner@repo@10","repo":"owner/repo","number":10,"created":1000,"checked":9500,"baseline":{"labels":["status:available"],"assignees":[],"state":"open"},"comments_seen":0,"last_comment_id":0,"merged":false}'
_relay_watch_write_state '{"v":1,"subscriber":"ses_alpha","key":"owner@repo@11","repo":"owner/repo","number":11,"created":1000,"checked":9500,"baseline":{"labels":["status:done"],"assignees":[],"state":"closed"},"comments_seen":1,"last_comment_id":100,"merged":false}'
_relay_watch_write_state '{"v":1,"subscriber":"ses_alpha","key":"owner@repo@12","repo":"owner/repo","number":12,"created":1000,"checked":1000,"baseline":{"labels":["status:done"],"assignees":[],"state":"closed"},"comments_seen":1,"last_comment_id":101,"merged":true}'

_relay_watch_due "$WATCHES_FILE" "$NOW" "$DUE_FILE"
due_numbers=$(jq -rs '[.[].state.number] | sort | join(",")' "$DUE_FILE")
assert_eq "10" "$due_numbers" "open issue due at +500s; closed issue skipped (<3600s); merged PR settled"

# After 3600s elapse, closed issue #11 becomes due again for reopen detection, while merged PR #12 stays settled.
_relay_watch_due "$WATCHES_FILE" 13200 "$DUE_FILE"
due_numbers_later=$(jq -rs '[.[].state.number] | sort | join(",")' "$DUE_FILE")
assert_eq "10,11" "$due_numbers_later" "closed issue re-polled after closed_interval; merged PR stays settled"

# 2. _relay_watch_diff marks merged PR state with merged=true.
WORK_DIR="${TEST_ROOT}/work"
mkdir -p "$WORK_DIR"
MOCK_ISSUE_JSON='{"state":"closed","state_reason":"completed","closed_at":"2026-12-07T00:00:00Z","updated_at":"2026-12-07T00:00:00Z","comments":0,"labels":[{"name":"status:done"}],"assignees":[],"user":{"login":"alice"},"pull_request":{"merged_at":"2026-12-07T00:00:00Z"}}'
entry_pr='{"watch":{"subscriber":"ses_beta","key":"owner@repo@20","repo":"owner/repo","number":20,"created_ms":1000000,"fresh":false},"state":{"v":1,"subscriber":"ses_beta","key":"owner@repo@20","repo":"owner/repo","number":20,"created":1000,"checked":5000,"baseline":{"labels":[],"assignees":[],"state":"open"},"comments_seen":0,"last_comment_id":0,"merged":false}}'
_relay_watch_one "$entry_pr" "$WORK_DIR" 10000
batch_file="${WORK_DIR}/watch-batch-ses_beta.jsonl"
assert_file_exists "$batch_file" "merged PR transition queued in subscriber batch"
merged_flag=$(jq -r '.state.merged' "$batch_file")
assert_eq "true" "$merged_flag" "merged PR transition sets state.merged=true"

# 3. Failed send writes exponential backoff, skips subscriber in _relay_watch_due, and clears on success.
BUS_SEND_RC=1
BUS_SEND_ERR="inbox full (50 pending)"
_relay_watch_send "$batch_file" "$WORK_DIR" 10000
backoff_file=$(_relay_watch_backoff_file "ses_beta")
assert_file_exists "$backoff_file" "failed send creates subscriber .send-backoff.json"
assert_eq "1" "$(jq -r '.failures' "$backoff_file")" "first failure count is 1"
assert_eq "300" "$(jq -r '.delay' "$backoff_file")" "first backoff delay is base (300s)"
assert_eq "10300" "$(jq -r '.backoff_until' "$backoff_file")" "first backoff_until is now+300"
assert_eq "inbox full (50 pending)" "$(jq -r '.reason' "$backoff_file")" "sanitized error reason recorded"

# Subscriber watches must be skipped during active backoff (zero due entries).
cat >"${TEST_ROOT}/beta-watches.json" <<'EOF'
[{"subscriber": "ses_beta", "key": "owner@repo@20", "repo": "owner/repo", "number": 20, "created_ms": 1000000, "fresh": false}]
EOF
_relay_watch_due "${TEST_ROOT}/beta-watches.json" 10100 "$DUE_FILE"
assert_eq "0" "$(wc -l <"$DUE_FILE" | tr -d ' ')" "backed-off subscriber skipped in _relay_watch_due"

# Second failure doubles delay to 600s; third clamps to max 900s.
_relay_watch_send "$batch_file" "$WORK_DIR" 10301
assert_eq "600" "$(jq -r '.delay' "$backoff_file")" "second failure doubles backoff delay to 600s"
_relay_watch_send "$batch_file" "$WORK_DIR" 10902
assert_eq "900" "$(jq -r '.delay' "$backoff_file")" "third failure caps backoff delay at max (900s)"

# Successful send clears backoff and persists settled merged state.
BUS_SEND_RC=0
BUS_SEND_ERR=""
_relay_watch_send "$batch_file" "$WORK_DIR" 12000
assert_file_absent "$backoff_file" "successful send clears .send-backoff.json"
saved_state=$(_relay_watch_state_file "ses_beta" "owner@repo@20")
assert_file_exists "$saved_state" "successful send writes watch state"
assert_eq "true" "$(jq -r '.merged' "$saved_state")" "persisted watch state records merged=true"

# 4. Prune cleans up orphan .send-backoff.json and removes empty subscriber directory.
BUS_SEND_RC=1
BUS_SEND_ERR="inbox full"
_relay_watch_send "$batch_file" "$WORK_DIR" 12500
assert_file_exists "$backoff_file" "re-created backoff file before prune test"
printf '[]\n' >"${TEST_ROOT}/empty-watches.json"
_relay_watch_prune_state "${TEST_ROOT}/empty-watches.json"
assert_file_absent "$backoff_file" "prune removes orphan .send-backoff.json"
assert_file_absent "${RELAY_STATE_DIR}/watch/ses_beta" "prune removes empty subscriber watch dir"

printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
