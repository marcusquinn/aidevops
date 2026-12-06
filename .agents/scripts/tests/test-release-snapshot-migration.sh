#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Real capture/bind/persistence helpers with an offline verified-resolver fixture.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d)
finish_test() {
	local status="$1"
	local line="$2"
	local command="$3"
	if [[ "$status" -ne 0 ]]; then
		printf 'FAIL: migration test line %s (status %s): %s\n' "$line" "$status" "$command" >&2
	fi
	rm -rf "$ROOT"
	return 0
}
trap 'finish_test "$?" "$LINENO" "$BASH_COMMAND"' EXIT
# shellcheck source=../full-loop-release-helper.sh
source "$SCRIPT_DIR/full-loop-release-helper.sh" help >/dev/null

FIRST=1111111111111111111111111111111111111111
SNAPSHOT=2222222222222222222222222222222222222222
BASE=0000000000000000000000000000000000000000
CASE_NUMBER=0
STATE='{}'
WRITES=0
READ_FAIL=0
BIND_FAIL=0
export SOURCE_JSON
SOURCE_JSON=$(jq -cn --arg first "$FIRST" --arg sha "$SNAPSHOT" --arg base "$BASE" \
	'{mode:"snapshot",requested_pr:41,source_pr:42,source_merge:$sha,snapshot_base:$base,
	expected_sources:[{pr:41,merge:$first},{pr:42,merge:$sha}]}')
cat >"$ROOT/resolver.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$SOURCE_JSON"
EOF

release_lane_read() {
	[[ "$READ_FAIL" == 0 ]] || return 1
	_AIDEVOPS_RELEASE_LANE_JSON="$STATE"
	_AIDEVOPS_RELEASE_LANE_HEAD="${READ_HEAD:-$FIRST}"
	return 0
}
_release_lane_write() {
	[[ "$BIND_FAIL" == 0 && "$3" == "$FIRST" ]] || return 1
	WRITES=$((WRITES + 1))
	STATE="$2"
	_AIDEVOPS_RELEASE_LANE_JSON="$STATE"
	return 0
}
reset_case() {
	CASE_NUMBER=$((CASE_NUMBER + 1))
	export AIDEVOPS_FULL_LOOP_RECEIPT_DIR="$ROOT/receipts-$CASE_NUMBER"
	WRITES=0 READ_FAIL=0 BIND_FAIL=0
	READ_HEAD="$FIRST"
	_AIDEVOPS_RELEASE_LANE_TOKEN=fixture
	STATE=$(jq -cn --arg sha "$SNAPSHOT" --arg base "$BASE" \
		'{schema_version:1,repository:"test/repo",active:true,source_pr:41,phase:"reserved",
		tag:null,terminal_receipt:null,snapshot_sha:$sha,snapshot_base:$base,
		expected_sources:"41",operation_token:"fixture"}')
	_full_loop_persist_release_authorization test/repo 41 "41@$FIRST"
	return $?
}
capture_snapshot() {
	_full_loop_capture_release_authorization test/repo 41 "$ROOT" "$ROOT/resolver.sh" "${1:-}"
	return $?
}
refuse_capture() {
	local name="$1"
	local before="$STATE"
	if capture_snapshot "${2:-}" >/dev/null 2>&1; then
		printf 'FAIL: accepted %s\n' "$name"
		exit 1
	fi
	[[ "$STATE" == "$before" && "$WRITES" == 0 ]] || exit 1
	[[ "$(_full_loop_read_release_authorization test/repo 41)" == "41@$FIRST" ]] || exit 1
	printf 'PASS: rejects %s before mutation\n' "$name"
	return 0
}

reset_case
capture_snapshot
[[ "$(_full_loop_read_release_authorization test/repo 41)" == "41@$FIRST,42@$SNAPSHOT" ]]
_full_loop_read_release_authorization_recovery_snapshot test/repo 41 | jq -e '.expected_sources | length == 1' >/dev/null
capture_snapshot
printf 'PASS: implicit legacy subset expands lane-first with prior evidence and replay\n'

reset_case
refuse_capture 'explicit incomplete CLI assertion' 41
reset_case
refuse_capture 'explicit conflicting merge assertion' "41@$SNAPSHOT,42@$SNAPSHOT"
original_source="$SOURCE_JSON"
for change in '.expected_sources |= map(select(.pr != 41))' '.expected_sources[0].merge="3333333333333333333333333333333333333333"'; do
	reset_case
	SOURCE_JSON=$(jq -c "$change" <<<"$original_source")
	refuse_capture 'missing or conflicting prior source'
done
SOURCE_JSON="$original_source"
for change in '.phase="preparing"' '.tag="v1.2.3"' '.terminal_receipt="failed"' '.prepublication_recovery={}' '.aggregate_recovery={}' '.aggregate_successor={}' '.reserved_authorization_refresh={}' '.source_pr=99' '.snapshot_sha="3333333333333333333333333333333333333333"' '.expected_sources="99"' '.expected_sources="41@3333333333333333333333333333333333333333"'; do
	reset_case
	STATE=$(jq -c "$change" <<<"$STATE")
	refuse_capture "$change"
done
reset_case
READ_FAIL=1
refuse_capture 'unavailable publisher lane'
reset_case
BIND_FAIL=1
refuse_capture 'CAS conflict'
reset_case
_AIDEVOPS_RELEASE_LANE_TOKEN=other-owner
refuse_capture 'stale ownership token'

reset_case
original_writer=$(declare -f _full_loop_write_release_authorization_record)
_full_loop_write_release_authorization_record() { return 1; }
if capture_snapshot; then exit 1; fi
jq -e '.snapshot_manifest_bound == true' <<<"$STATE" >/dev/null
[[ "$(_full_loop_read_release_authorization test/repo 41)" == "41@$FIRST" ]]
eval "$original_writer"
capture_snapshot
[[ "$(_full_loop_read_release_authorization test/repo 41)" == "41@$FIRST,42@$SNAPSHOT" ]]
printf 'PASS: interrupted local persistence resumes the identical lane-bound snapshot\n'

reset_case
# Host-independent: signing/publisher preflights and history fetch depend on the
# runner's SSH key, GitHub account and network, not the assertion logic under test.
release_signing_preflight() { return 0; }
_full_loop_release_publisher_preflight() { return 0; }
_full_loop_release_ensure_full_history() { return 0; }
_full_loop_release_guard_competing_lane() { return 0; }
_full_loop_release_guard_existing() {
	[[ "$3" == "$EXPECTED_ARGUMENT" ]]
	return $?
}
EXPECTED_ARGUMENT="41@$FIRST"
_full_loop_release_start_new test/repo 41 patch incremental ""
EXPECTED_ARGUMENT="41,42"
_full_loop_release_start_new test/repo 41 patch incremental "41,42"
printf 'PASS: start preserves explicit assertions and reuses persisted authorization on implicit retries\n'

# The real acquisition/CAS path must retain an abandoned pin even when main
# advanced. The resolver fixture represents the original isolated snapshot.
abandon_snapshot() {
	STATE=$(jq -c --arg head "$FIRST" '
		.active=false | .phase="terminal" | .terminal_receipt="abandoned-prepublication"
		| .reservation_contract="fenced-prepublication/v1"
		| .reservation_recovery={observed_head:$head,reason:"verified-dead-executor"}
	' <<<"$STATE")
	WRITES=0
	return 0
}
reset_abandoned() {
	reset_case
	capture_snapshot
	abandon_snapshot
	return 0
}
_full_loop_release_reap_with_lane() { return 0; }
_full_loop_release_guard_existing() { return 2; }
_full_loop_recovery_dead_preparing() { return 2; }
_full_loop_release_resolve_persisted_intent() {
	printf 'FAIL: snapshot retry entered legacy aggregation resolver\n' >&2
	return 1
}
_release_lane_executor_capture() {
	printf '{"host_id":"test-host","pid":123,"started_at":"new-executor"}\n'
	return 0
}
_full_loop_release_run_new() {
	[[ "$5" == "${EXPECTED_RUN_ARGUMENT-$MANIFEST}" ]] || return 1
	capture_snapshot "$5" || return 1
	jq -e --arg sha "$SNAPSHOT" '.active == true and .phase == "reserved"
		and .snapshot_sha == $sha and .snapshot_manifest_bound == true
		and .terminal_receipt == null and .executor.started_at == "new-executor"
		and .reservation_retry.previous.terminal_receipt == "abandoned-prepublication"' <<<"$STATE" >/dev/null || return 1
	return $?
}
MANIFEST="41@$FIRST,42@$SNAPSHOT"
for assertion in "" "41,42" "$MANIFEST"; do
	reset_abandoned
	prior_authorization=$(_full_loop_read_release_authorization_recovery_snapshot test/repo 41)
	_full_loop_release_start_new test/repo 41 patch incremental "$assertion"
	[[ "$WRITES" -gt 0 && "$(_full_loop_read_release_authorization test/repo 41)" == "$MANIFEST" ]]
	[[ "$(_full_loop_read_release_authorization_recovery_snapshot test/repo 41)" == "$prior_authorization" ]]
done
printf 'PASS: abandoned snapshot retry rotates executor via CAS, preserves pin and authorization audit\n'

reset_case
_full_loop_write_release_authorization_record() { return 1; }
if capture_snapshot; then exit 1; fi
eval "$original_writer"
abandon_snapshot
_full_loop_release_start_new test/repo 41 patch incremental ""
[[ "$(_full_loop_read_release_authorization test/repo 41)" == "$MANIFEST" ]]
_full_loop_read_release_authorization_recovery_snapshot test/repo 41 | jq -e '.expected_sources | length == 1' >/dev/null
printf 'PASS: entrypoint resumes abandoned lane-first migration after local authorization persistence failed\n'

for assertion in "" "$MANIFEST"; do
	reset_case
	abandon_snapshot
	EXPECTED_RUN_ARGUMENT="$assertion"
	_full_loop_release_start_new test/repo 41 patch incremental "$assertion"
	[[ "$(_full_loop_read_release_authorization test/repo 41)" == "$MANIFEST" ]]
done
unset EXPECTED_RUN_ARGUMENT
printf 'PASS: abandoned unbound legacy subset preserves omission and checks explicit full manifest at the pin\n'

# A first capture may bind the manifest before its first local record exists.
reset_case
export AIDEVOPS_FULL_LOOP_RECEIPT_DIR="$ROOT/first-authorization-write"
original_persist=$(declare -f _full_loop_persist_release_authorization)
_full_loop_persist_release_authorization() { return 1; }
if capture_snapshot; then exit 1; fi
eval "$original_persist"
abandon_snapshot
before="$STATE"
if _full_loop_release_start_new test/repo 41 patch incremental 41; then exit 1; fi
[[ "$STATE" == "$before" && "$WRITES" == 0 ]]
_full_loop_release_start_new test/repo 41 patch incremental ""
[[ "$(_full_loop_read_release_authorization test/repo 41)" == "$MANIFEST" ]]
printf 'PASS: absent first authorization record resumes the bound pin and still refuses incomplete assertions\n'

for assertion in "41,42,43" 41 "41@$SNAPSHOT,42@$SNAPSHOT"; do
	reset_abandoned
	before="$STATE"
	if _full_loop_release_start_new test/repo 41 patch incremental "$assertion"; then exit 1; fi
	[[ "$STATE" == "$before" && "$WRITES" == 0 ]]
done
printf 'PASS: changed, incomplete and conflicting assertions refuse before acquisition or version/tag mutation\n'

reset_abandoned
STATE=$(jq -c '.expected_sources="99"' <<<"$STATE")
before="$STATE"
if _full_loop_release_start_new test/repo 41 patch incremental ""; then exit 1; fi
[[ "$STATE" == "$before" && "$WRITES" == 0 ]]
printf 'PASS: mismatched lane authority refuses before mutation\n'

for change in '.tag="v1.2.3"' '.prepublication_recovery={}' '.reservation_recovery.observed_head="bad"' '.reservation_contract=null'; do
	reset_abandoned
	STATE=$(jq -c "$change" <<<"$STATE")
	before="$STATE"
	if release_lane_acquire test/repo 41 "$MANIFEST"; then exit 1; fi
	[[ "$STATE" == "$before" && "$WRITES" == 0 ]]
done
reset_abandoned
BIND_FAIL=1
before="$STATE"
if release_lane_acquire test/repo 41 "$MANIFEST"; then exit 1; fi
[[ "$STATE" == "$before" && "$WRITES" == 0 ]]
printf 'PASS: conflicting artifacts, invalid abandonment proof and CAS loss remain fenced\n'

reset_abandoned
_full_loop_recovery_dead_preparing() {
	# A competing PR acquires and abandons the lane after manifest selection.
	STATE=$(jq -c '.source_pr=99' <<<"$STATE") || return 1
	READ_HEAD="$SNAPSHOT"
	return 2
}
rc=0
_full_loop_release_start_new test/repo 41 patch incremental "" || rc=$?
[[ "$rc" -eq 75 && "$WRITES" == 0 ]]
jq -e '.active == false and .source_pr == 99' <<<"$STATE" >/dev/null
[[ "$(_full_loop_read_release_authorization test/repo 41)" == "$MANIFEST" ]]
printf 'PASS: intervening abandoned reservation from another source refuses selected-head drift before CAS\n'
