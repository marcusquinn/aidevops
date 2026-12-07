#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Offline production functions: remote fixtures never publish or touch a real lane.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../release-lane-helper.sh
source "$SCRIPT_DIR/release-lane-helper.sh"
# shellcheck source=../full-loop-release-aggregate-recovery.sh
source "$SCRIPT_DIR/full-loop-release-aggregate-recovery.sh"
# shellcheck source=../full-loop-release-foreign-recovery.sh
source "$SCRIPT_DIR/full-loop-release-foreign-recovery.sh"
export AIDEVOPS_RELEASE_NOTICES=false
# Process liveness is host state: pin it so the own-host cases are deterministic.
OBSERVED=live
_release_lane_executor_observe() {
	printf '{"state":"%s","reason":"fixture"}\n' "$OBSERVED"
	return 0
}

BASE=$(jq -cn '{schema_version:1,repository:"test/repo",source_pr:101,
	active:true,phase:"preparing",tag:null,terminal_receipt:null,
	operation_token:"original",reservation_contract:"fenced-prepublication/v1",
	preparing_contract:"fenced-preparing/v1",intended_tag:"v1.2.4",
	updated_at:"2020-01-01T00:00:00Z",lease_at:"2020-01-01T00:00:00Z",
	executor:{host_id:("a"*64),pid:123,started_at:"fixture"},
	snapshot_sha:("1"*40),snapshot_base:("2"*40),expected_sources:"101",
	snapshot_manifest_bound:true}')
STATE="$BASE"
HEAD_SHA="1111111111111111111111111111111111111111"
FAULT=""
PERMISSION=true
WRITES=0
NOTICE_FILE=$(mktemp)
trap 'rm -f "$NOTICE_FILE"' EXIT

release_lane_read() {
	_AIDEVOPS_RELEASE_LANE_JSON="$STATE"
	_AIDEVOPS_RELEASE_LANE_HEAD="$HEAD_SHA"
	return 0
}
_release_lane_write() {
	local repo="$1" state="$2" expected="$3"
	[[ "$repo" == test/repo && "$expected" == "$HEAD_SHA" && "$FAULT" != cas ]] || return 2
	STATE="$state"
	HEAD_SHA="2222222222222222222222222222222222222222"
	WRITES=$((WRITES + 1))
	_AIDEVOPS_RELEASE_LANE_JSON="$STATE"
	return 0
}
gh() {
	local args="$*"
	local endpoint=""
	case "$args" in
	'api repos/test/repo --jq '*) printf '%s\n' "$PERMISSION" ;;
	*'comments?per_page=100'*) jq -r '.body // ""' "$NOTICE_FILE" ;;
	*'git/matching-refs/tags/v'*)
		[[ "$FAULT" != tags-unknown ]] || return 1
		if [[ "$FAULT" == base-missing ]]; then printf 'refs/tags/v1.2.2\nrefs/tags/v1.2.3-rc1\n'
		else printf 'refs/tags/v1.2.2\nrefs/tags/v1.2.3\nrefs/tags/v1.2.3-rc1\n'; fi
		[[ "$FAULT" != newer-tag ]] || printf 'refs/tags/v1.2.4\n'
		[[ "$FAULT" != newer-prerelease ]] || printf 'refs/tags/v1.2.4-rc1\n'
		[[ "$FAULT" != newer-major ]] || printf 'refs/tags/v2.0.0\n' ;;
	*'repos/test/repo/pulls'*)
		[[ "$FAULT" != pr-unknown ]] || return 1
		if [[ "$FAULT" == pr ]]; then printf '1\n'; else printf '0\n'; fi ;;
	*'Formula/aidevops.rb'*)
		[[ "$FAULT" != homebrew-unknown ]] || return 1
		[[ "$FAULT" != homebrew-malformed ]] || return 0
		printf 'class Aidevops < Formula\n'
		if [[ "$FAULT" == homebrew ]]; then
			printf '  url "https://github.com/marcusquinn/aidevops/archive/refs/tags/v1.2.4.tar.gz"\n'
		else
			printf '  url "https://github.com/marcusquinn/aidevops/archive/refs/tags/v1.2.3.tar.gz"\n'
		fi ;;
	'api --include --silent '*)
		case "$args" in
		*'/ref/tags/'*) endpoint=tag ;;
		*'/ref/aidevops/'*) endpoint=staging ;;
		*'/ref/heads/'*) endpoint=branch ;;
		*'/releases/tags/'*) endpoint=github ;;
		*) return 1 ;;
		esac
		if [[ "$FAULT" == "$endpoint" ]]; then printf 'HTTP/2 200\n'; return 0; fi
		if [[ "$FAULT" == "$endpoint-unknown" ]]; then printf 'HTTP/2 503\n'; return 1; fi
		printf 'HTTP/2 404\n'; return 1 ;;
	*) return 1 ;;
	esac
	return 0
}
npm() {
	local args="$*"
	if [[ "$args" == *aidevops@* ]]; then
		[[ "$FAULT" != npm ]] || { printf '1.2.4\n'; return 0; }
		[[ "$FAULT" != npm-unknown ]] || return 1
		printf 'E404 version absent\n'
		return 1
	fi
	printf '"1.2.3"\n'
	return 0
}
bash() {
	local helper="$1"
	[[ "$helper" == "$SCRIPT_DIR/gh-write-helper.sh" ]] || return 1
	python3 -c 'import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
old = json.loads(p.read_text() or "{}")
p.write_text(json.dumps({"count": old.get("count", 0) + 1, "body": sys.stdin.read()}))' "$NOTICE_FILE"
	return 0
}
refused() {
	local label="$1" before="$STATE"
	if _full_loop_release_recover_foreign_preparing test/repo 101; then
		printf 'FAIL recovery unexpectedly accepted: %s\n' "$label"
		exit 1
	fi
	[[ "$STATE" == "$before" && "$WRITES" == 0 ]] || exit 1
	printf 'PASS recovery refuses %s\n' "$label"
	return 0
}

for FAULT in tag staging branch pr github npm homebrew tag-unknown staging-unknown branch-unknown pr-unknown github-unknown npm-unknown homebrew-unknown homebrew-malformed cas; do
	STATE="$BASE"
	refused "$FAULT"
done
FAULT=""
for PERMISSION in false unknown; do refused "authority $PERMISSION"; done
PERMISSION=true
for transform in 'del(.preparing_contract)' '.phase="publication-committing"' '.tag="v1.2.4"' '.aggregate_recovery={}' '.intended_tag="bad"' '.lease_at="invalid"' '.lease_at=null' '.executor=null' '.executor.host_id="invalid"' '.source_pr=202'; do
	STATE=$(jq -c "$transform" <<<"$BASE")
	refused "$transform"
done
STATE=$(jq -c --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '.lease_at=$now' <<<"$BASE")
refused 'fresh lease overrides stale updated_at'
STATE=$(jq -c '.lease_at="2099-01-01T00:00:00Z"' <<<"$BASE")
refused 'future lease'
LEASE=$(python3 -I "$SCRIPT_DIR/release-lane-owner.py" foreign-lease <<<"$BASE")
STATE=$(jq -c --argjson lease "$LEASE" '.executor.host_id=$lease.caller_host_id' <<<"$BASE")
refused 'same host cannot use foreign recovery'

# A concurrent retry must not post while the winning recovery is still notifying.
pending=$(jq -c --arg head "$HEAD_SHA" '.foreign_recovery={observed_head:$head}' <<<"$BASE")
if _full_loop_release_foreign_notice test/repo 101 "$pending"; then exit 1; fi
[[ ! -s "$NOTICE_FILE" ]] || exit 1
printf 'PASS concurrent notification retry cannot post a duplicate\n'

# The old timestamp fallback is allowed only with the new launcher's contract.
STATE=$(jq -c 'del(.lease_at)' <<<"$BASE")
_AIDEVOPS_RELEASE_LANE_TOKEN="original"
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
jq -e '.active == false and .terminal_receipt == "abandoned-prepublication"
	and .operation_token != "original" and .foreign_recovery.lease_age_seconds >= 7200
	and .foreign_recovery.staging_ref == "absent" and .foreign_recovery.protected_pr == "absent"' <<<"$STATE"
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
if _full_loop_release_fence_preparing test/repo 101 v1.2.4 claim; then exit 1; fi
if release_lane_update test/repo 101 remote-publication v1.2.4; then exit 1; fi
report=$(release_lane_liveness_report "$STATE")
[[ "$report" == *inactive-lane* ]] || exit 1
_release_lane_abandoned_snapshot_reservation "$STATE"
RECOVERED="$STATE"
release_lane_acquire test/repo 101 101
jq -e '.active == true and .phase == "reserved" and .snapshot_sha == ("1"*40)
	and .reservation_retry.previous.foreign_recovery != null' <<<"$STATE"
STATE="$RECOVERED"
release_lane_acquire test/repo 202 202
jq -e '.active == true and .source_pr == 202 and .phase == "reserved"' <<<"$STATE"
printf 'PASS recovery is idempotent, fences a late executor, preserves same-source pin and admits a competitor\n'

# Opposite race ordering: a successful publication claim is never recoverable.
STATE=$(jq -c 'del(.preparing_contract,.intended_tag,.reservation_contract)' <<<"$BASE")
_AIDEVOPS_RELEASE_LANE_TOKEN="original"
_full_loop_release_fence_preparing test/repo 101 v1.2.4 arm
jq -e '.reservation_contract == "fenced-prepublication/v1"' <<<"$STATE"
_full_loop_release_fence_preparing test/repo 101 v1.2.4 claim
jq -e '.phase == "publication-committing" and .tag == "v1.2.4" and .lease_at != "2020-01-01T00:00:00Z"' <<<"$STATE"
WRITES=0
refused 'publication claim wins before recovery'
printf 'PASS publication claim and recovery are mutually exclusive\n'

# GH#41598: a foreign reserved lane reopened after a failed pre-publication
# attempt has no fenced-preparing contract; its token CAS to preparing is the gate.
RESERVED_BASE=$(jq -c 'del(.preparing_contract,.intended_tag,.lease_at)
	| .phase="reserved"
	| .prepublication_recovery={previous_phase:"reconcile-required",
		previous_updated_at:"2020-01-01T00:00:00Z",failed_source_pr:101,
		failed_source_merge:("3"*40),attempted_tag:"v1.2.4",
		failed_expected_sources:"101",current_expected_sources:"101",
		recovered_at:"2020-01-01T00:00:00Z"}' <<<"$BASE")
ORIGINAL_TOKEN=$(jq -r '.operation_token' <<<"$RESERVED_BASE")
HEAD_SHA="1111111111111111111111111111111111111111"
WRITES=0
: >"$NOTICE_FILE"
for FAULT in tag staging branch pr github npm homebrew tag-unknown npm-unknown homebrew-unknown cas; do
	STATE="$RESERVED_BASE"
	refused "reserved failed-prepublication with $FAULT"
done
FAULT=""
PERMISSION=false
STATE="$RESERVED_BASE"
refused 'reserved failed-prepublication without write authority'
PERMISSION=true
for transform in '.prepublication_recovery.previous_phase="preparing"' '.prepublication_recovery.attempted_tag="bad"' \
	'.prepublication_recovery=[]' 'del(.reservation_contract)' '.aggregate_recovery={}' '.tag="v1.2.4"' \
	'.updated_at="invalid"' '.executor=null'; do
	STATE=$(jq -c "$transform" <<<"$RESERVED_BASE")
	refused "reserved $transform"
done
STATE=$(jq -c --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '.updated_at=$now' <<<"$RESERVED_BASE")
refused 'reserved failed-prepublication with a fresh update'
OWN_BASE=$(jq -c --argjson lease "$LEASE" '.executor.host_id=$lease.caller_host_id' <<<"$RESERVED_BASE")
for OBSERVED in live unknown; do
	STATE="$OWN_BASE"
	refused "reserved failed-prepublication on the executor host with a $OBSERVED executor"
done
OBSERVED=dead
STATE=$(jq -c --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '.updated_at=$now' <<<"$OWN_BASE")
refused 'own-host reserved failed-prepublication inside the 5-minute grace'
STATE=$(jq -c '.updated_at="2099-01-01T00:00:00Z"' <<<"$OWN_BASE")
refused 'own-host reserved failed-prepublication with a future timestamp'
for FAULT in tag staging branch pr github npm homebrew tag-unknown npm-unknown homebrew-unknown cas; do
	STATE="$OWN_BASE"
	refused "own-host reserved failed-prepublication with $FAULT"
done
FAULT=""
PERMISSION=false
STATE="$OWN_BASE"
refused 'own-host reserved failed-prepublication without write authority'
PERMISSION=true
for transform in '.tag="v1.2.4"' 'del(.reservation_contract)' '.aggregate_recovery={}' '.prepublication_recovery.previous_phase="preparing"' '.executor=null'; do
	STATE=$(jq -c "$transform" <<<"$OWN_BASE")
	refused "own-host reserved $transform"
done
# A preparing lane on this host keeps its own dead-preparing path; never this one.
STATE=$(jq -c --argjson lease "$LEASE" '.executor.host_id=$lease.caller_host_id' <<<"$BASE")
refused 'own-host preparing lane (not a reserved failed pre-publication lane)'
# GH#41597: refusals must name a reason on stderr, never exit silently.
STATE="$OWN_BASE"
OBSERVED=live
reason_output=$(_full_loop_release_recover_foreign_preparing test/repo 101 2>&1 >/dev/null || true)
[[ "$reason_output" == *'Reservation recovery refused'*'aidevops release status 101'* ]] || {
	printf 'FAIL own-host refusal printed no reason: %s\n' "$reason_output"
	exit 1
}
printf 'PASS own-host refusal names its reason\n'
OBSERVED=dead
STATE=$(jq -c 'del(.prepublication_recovery)' <<<"$RESERVED_BASE")
rc=0
_full_loop_release_recover_foreign_preparing test/repo 101 || rc=$?
[[ "$rc" == 3 && "$WRITES" == 0 ]] || { printf 'FAIL untouched reservation did not delegate (rc=%s)\n' "$rc"; exit 1; }
printf 'PASS untouched reservation still delegates to the local dead-owner path\n'

STATE="$RESERVED_BASE"
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
jq -e --arg original "$ORIGINAL_TOKEN" '.active == false and .phase == "terminal"
	and .terminal_receipt == "abandoned-prepublication" and .operation_token != $original
	and .reservation_recovery.reason == "verified-foreign-failed-prepublication"
	and .foreign_recovery.attempted_tag == "v1.2.4" and .foreign_recovery.lease_age_seconds >= 7200
	and ([.foreign_recovery | .remote_tag, .staging_ref, .protected_branch, .protected_pr,
		.github_release, .npm, .homebrew] | all(. == "absent"))' <<<"$STATE" >/dev/null
[[ "$(jq -r .body "$NOTICE_FILE")" == *'verified-foreign-failed-prepublication'*'v1.2.4'* ]] || exit 1
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
_AIDEVOPS_RELEASE_LANE_TOKEN="$ORIGINAL_TOKEN"
if release_lane_update test/repo 101 preparing; then exit 1; fi
if _release_lane_abandoned_snapshot_reservation "$STATE"; then exit 1; fi
RECOVERED="$STATE"
if release_lane_acquire test/repo 101 101; then exit 1; fi
[[ "$STATE" == "$RECOVERED" && "$WRITES" == 1 ]] || exit 1
release_lane_acquire test/repo 202 202
jq -e '.active == true and .source_pr == 202 and .phase == "reserved"
	and (.snapshot_sha // null) == null' <<<"$STATE" >/dev/null
printf 'PASS reserved failed-prepublication recovery is idempotent, fences the reopen, refuses snapshot reuse and admits a fresh source\n'

# GH#41597: the reopened lane's executor ran on THIS host and is proven dead. It
# has no foreign lease to age, yet it must not dead-end: recover-reservation
# proves the executor dead here, re-proves all seven artifacts absent and rotates
# the token exactly like the foreign path.
WRITES=0
HEAD_SHA="1111111111111111111111111111111111111111"
: >"$NOTICE_FILE"
OBSERVED=dead
STATE="$OWN_BASE"
_AIDEVOPS_RELEASE_LANE_TOKEN="$ORIGINAL_TOKEN"
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
jq -e --arg original "$ORIGINAL_TOKEN" '.active == false and .phase == "terminal"
	and .terminal_receipt == "abandoned-prepublication" and .operation_token != $original
	and .reservation_recovery.reason == "verified-dead-own-failed-prepublication"
	and .foreign_recovery.attempted_tag == "v1.2.4" and .foreign_recovery.lease_age_seconds >= 300
	and ([.foreign_recovery | .remote_tag, .staging_ref, .protected_branch, .protected_pr,
		.github_release, .npm, .homebrew] | all(. == "absent"))' <<<"$STATE" >/dev/null
[[ "$(jq -r .body "$NOTICE_FILE")" == *'verified-dead-own-failed-prepublication'*'v1.2.4'* ]] || exit 1
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
if release_lane_update test/repo 101 preparing; then exit 1; fi
if _release_lane_abandoned_snapshot_reservation "$STATE"; then exit 1; fi
RECOVERED="$STATE"
if release_lane_acquire test/repo 101 101; then exit 1; fi
[[ "$STATE" == "$RECOVERED" && "$WRITES" == 1 ]] || exit 1
release_lane_acquire test/repo 202 202
jq -e '.active == true and .source_pr == 202 and .phase == "reserved"
	and (.snapshot_sha // null) == null' <<<"$STATE" >/dev/null
printf 'PASS own-host dead tagless reserved failed-prepublication lane is recovered, fenced and releases the lane\n'

# GH#41775: an untouched reserved lane (never preparing) held by a foreign or
# unrecognised identity is recoverable when no tag newer than its base exists.
UNTOUCHED=$(jq -c 'del(.prepublication_recovery) | .snapshot_base_tag="v1.2.3"' <<<"$RESERVED_BASE")
HEAD_SHA="1111111111111111111111111111111111111111"
WRITES=0
: >"$NOTICE_FILE"
for FAULT in newer-tag newer-prerelease newer-major tags-unknown base-missing cas; do
	STATE="$UNTOUCHED"
	refused "untouched reservation with $FAULT"
done
FAULT=""
PERMISSION=false
STATE="$UNTOUCHED"
refused 'untouched reservation without write authority'
PERMISSION=true
for transform in '.snapshot_base_tag="bad"' '.preparing_recovery={}' '.intended_tag="v1.2.4"'; do
	STATE=$(jq -c "$transform" <<<"$UNTOUCHED")
	rc=0
	_full_loop_release_recover_foreign_preparing test/repo 101 || rc=$?
	[[ "$rc" != 0 && "$WRITES" == 0 ]] || { printf 'FAIL untouched %s accepted\n' "$transform"; exit 1; }
done
LOCAL_ID=$(jq -r '.caller_host_id' <<<"$LEASE")
for transform in '.lease_at=(now|strftime("%Y-%m-%dT%H:%M:%SZ"))' ".executor.host_id=\"$LOCAL_ID\""; do
	STATE=$(jq -c "$transform" <<<"$UNTOUCHED")
	rc=0
	_full_loop_release_recover_foreign_preparing test/repo 101 || rc=$?
	[[ "$rc" == 3 && "$WRITES" == 0 ]] || { printf 'FAIL untouched not delegated (%s, rc=%s)\n' "$transform" "$rc"; exit 1; }
done
STATE="$UNTOUCHED"
ORIGINAL_TOKEN=$(jq -r '.operation_token' <<<"$STATE")
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
jq -e --arg original "$ORIGINAL_TOKEN" '.active == false and .terminal_receipt == "abandoned-prepublication"
	and .operation_token != $original and .reservation_recovery.reason == "verified-foreign-untouched-reservation"
	and .foreign_recovery.snapshot_base_tag == "v1.2.3" and .foreign_recovery.newer_remote_tag == "absent"
	and .foreign_recovery.lease_age_seconds >= 7200' <<<"$STATE" >/dev/null
_full_loop_release_recover_foreign_preparing test/repo 101
[[ "$WRITES" == 1 && "$(jq .count "$NOTICE_FILE")" == 1 ]] || exit 1
_AIDEVOPS_RELEASE_LANE_TOKEN="$ORIGINAL_TOKEN"
if release_lane_update test/repo 101 preparing; then exit 1; fi
_release_lane_abandoned_snapshot_reservation "$STATE"
RECOVERED="$STATE"
for transform in '.foreign_recovery.newer_remote_tag="present"' '.foreign_recovery.snapshot_base_tag="v1.2.2"' \
	'.foreign_recovery.lease_age_seconds=60' '.intended_tag="v1.2.4"'; do
	if _release_lane_abandoned_snapshot_reservation "$(jq -c "$transform" <<<"$RECOVERED")"; then
		printf 'FAIL untouched snapshot reuse accepted %s\n' "$transform"; exit 1
	fi
done
release_lane_acquire test/repo 101 101
jq -e '.active == true and .source_pr == 101 and .phase == "reserved" and .snapshot_sha == ("1"*40)
	and .reservation_retry.previous.reservation_recovery.reason == "verified-foreign-untouched-reservation"' \
	<<<"$STATE" >/dev/null || { printf 'FAIL same-source retry did not preserve the pinned snapshot\n'; exit 1; }
printf 'PASS untouched foreign reservation recovery is guarded, idempotent, fences the original token and allows same-source retry\n'
