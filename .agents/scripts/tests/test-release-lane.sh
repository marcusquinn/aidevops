#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Release-lane ownership and setup coordination regression tests.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="$TEST_ROOT/home"
mkdir -p "$HOME"

# shellcheck source=../release-lane-helper.sh
source "${SCRIPT_DIR}/release-lane-helper.sh"

TESTS_RUN=0
TESTS_FAILED=0

assert_result() {
	local name="$1"
	local passed="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" == "true" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s\n' "$name"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

run_competing_source_test() {
	local output=""
	local rc=0
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"remote-publication","tag":"v1.2.3","operation_token":"token-old"}'
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	output=$(release_lane_acquire test/repo 202 202 2>&1) || rc=$?
	[[ "$rc" -eq 75 && "$output" == *"source_pr=101"* && "$output" == *"aidevops release reconcile 101"* ]]
	return $?
}

run_same_source_adoption_test() {
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"remote-publication","tag":"v1.2.3","operation_token":"token-old"}'
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	release_lane_acquire test/repo 101 101 >/dev/null
	[[ "$_AIDEVOPS_RELEASE_LANE_RESULT" == "adopted" ]]
	return $?
}

run_terminal_lane_reacquire_test() {
	local written=""
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":false,"source_pr":101,"phase":"terminal","tag":"v1.2.3","operation_token":"token-old"}'
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		[[ "$repo" == "test/repo" && "$expected_head" == "1111111111111111111111111111111111111111" ]] || return 1
		written="$state_json"
		[[ "$(jq -r '.active' <<<"$written")" == "true" && "$(jq -r '.source_pr' <<<"$written")" == "202" ]]
		return $?
	}
	release_lane_acquire test/repo 202 '202@2222222222222222222222222222222222222222' >/dev/null
	[[ "$_AIDEVOPS_RELEASE_LANE_RESULT" == "acquired" ]]
	return $?
}

run_setup_guard_test() {
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"exact-tag-deployment","tag":"v1.2.3","operation_token":"token-old"}'
		return 0
	}
	if release_lane_setup_guard test/repo >/dev/null 2>&1; then
		return 1
	fi
	AIDEVOPS_RELEASE_LANE_SOURCE_PR=101 AIDEVOPS_RELEASE_LANE_TAG=v1.2.3 \
		release_lane_setup_guard test/repo
	return $?
}

run_setup_guard_contained_release_test() (
	local origin="$TEST_ROOT/lane-origin.git"
	local source="$TEST_ROOT/lane-source"
	local git_env=(env GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid)
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"exact-tag-deployment","tag":"v1.2.3","operation_token":"token-old"}'
		return 0
	}
	git init -q --bare "$origin" || return 1
	git init -q "$source" || return 1
	git -C "$source" remote add origin "$origin" || return 1
	"${git_env[@]}" git -C "$source" commit -q --allow-empty -m base || return 1
	local base=""
	base=$(git -C "$source" rev-parse HEAD) || return 1
	"${git_env[@]}" git -C "$source" commit -q --allow-empty -m release || return 1
	git -C "$source" tag v1.2.3 || return 1
	git -C "$source" push -q origin HEAD:refs/heads/main refs/tags/v1.2.3 || return 1
	"${git_env[@]}" git -C "$source" commit -q --allow-empty -m later || return 1
	# Simulate the canonical session guard: any fetch is forbidden. Matching
	# lightweight and annotated tags must both work without mutating refs.
	git() {
		if [[ " $* " == *" fetch "* ]]; then return 75; fi
		command git "$@"
		return $?
	}
	release_lane_setup_guard test/repo "$source" >/dev/null 2>&1 || return 1
	if _release_lane_source_contains_tag "$source" v9.9.9; then return 1; fi
	command git -C "$source" tag -d v1.2.3 >/dev/null || return 1
	"${git_env[@]}" git -C "$source" -c tag.gpgSign=false tag -a v1.2.3 HEAD~1 -m release || return 1
	command git -C "$source" push -q --force origin refs/tags/v1.2.3 || return 1
	release_lane_setup_guard test/repo "$source" >/dev/null 2>&1 || return 1
	# A mismatching local ref cannot be trusted when fetch is forbidden.
	command git -C "$source" tag -f v1.2.3 "$base" >/dev/null 2>&1 || return 1
	if release_lane_setup_guard test/repo "$source" >/dev/null 2>&1; then return 1; fi
	unset -f git
	# A local tag that points elsewhere must not bypass: origin's tag wins.
	git -C "$source" tag -f v1.2.3 "$base" >/dev/null 2>&1 || return 1
	release_lane_setup_guard test/repo "$source" >/dev/null 2>&1 || return 1
	# Source behind the tag stays blocked.
	git -C "$source" reset -q --hard "$base" || return 1
	if release_lane_setup_guard test/repo "$source" >/dev/null 2>&1; then
		return 1
	fi
	# No source root keeps the historical fail-closed behaviour.
	if release_lane_setup_guard test/repo >/dev/null 2>&1; then
		return 1
	fi
	return 0
)

run_setup_guard_pulse_recovery_test() (
	local state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"exact-tag-deployment","tag":"v1.2.3","operation_token":"token-old","stale_runtime_recovery":{"type":"stale-runtime/v1","attempt_head":"1111111111111111111111111111111111111111","failed_phase":"exact-tag-deployment","deferred_at":"2026-09-21T00:20:08Z"}}'
	local malformed=""
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		return 0
	}
	AIDEVOPS_PULSE_RUNTIME_RECOVERY_ACTIVE=1 release_lane_setup_guard test/repo || return 1
	if release_lane_setup_guard test/repo >/dev/null 2>&1; then
		return 1
	fi
	for malformed in \
		'{}' \
		'{"type":"other","attempt_head":"1111111111111111111111111111111111111111","failed_phase":"exact-tag-deployment","deferred_at":"2026-09-21T00:20:08Z"}' \
		'{"type":"stale-runtime/v1","attempt_head":"invalid","failed_phase":"exact-tag-deployment","deferred_at":"2026-09-21T00:20:08Z"}' \
		'{"type":"stale-runtime/v1","attempt_head":"1111111111111111111111111111111111111111","failed_phase":"remote-publication","deferred_at":"2026-09-21T00:20:08Z"}' \
		'{"type":"stale-runtime/v1","attempt_head":"1111111111111111111111111111111111111111","failed_phase":"exact-tag-deployment","deferred_at":"invalid"}'; do
		state=$(jq -cn --argjson recovery "$malformed" \
			'{schema_version:1,repository:"test/repo",active:true,source_pr:101,phase:"exact-tag-deployment",tag:"v1.2.3",operation_token:"token-old",stale_runtime_recovery:$recovery}') || return 1
		if AIDEVOPS_PULSE_RUNTIME_RECOVERY_ACTIVE=1 release_lane_setup_guard test/repo >/dev/null 2>&1; then
			return 1
		fi
	done
	return 0
)

run_merge_guard_test() (
	local state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"remote-publication","tag":"v1.2.3","operation_token":"token-old"}'
	local output=""
	local rc=0
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		return 0
	}
	gh() {
		local endpoint="${2:-}"
		case "$endpoint" in
		"repos/test/repo/pulls/404")
			jq -cn '{number:404,state:"open",base:{ref:"main",sha:("4" * 40)},
				head:{sha:("5" * 40)},body:(
				"Aidevops-Release-Aggregator-PR: 404\n"
				+ "Aidevops-Release-Aggregates: 101@" + ("1" * 40)
			)}'
			;;
		"repos/test/repo/pulls/404/files?per_page=1") printf '0\n' ;;
		*) return 1 ;;
		esac
		return 0
	}
	output=$(AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
		release_lane_merge_guard test/repo 202 main feature/ordinary 2>&1) || rc=$?
	[[ "$rc" -eq 0 && -z "$output" ]] || return 1
	AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
		release_lane_merge_guard test/repo 101 main feature/release-owner || return 1
	AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
		release_lane_merge_guard test/repo 303 main chore/release-v1.2.3-provenance || return 1
	AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
		release_lane_merge_guard test/repo 404 main release/aggregate-recovery || return 1
	for recovery_phase in aggregation-recovery aggregation-recovery-refresh aggregate-publication-committing reserved-authorization-refresh aggregation-successor-preparing; do
		state=$(jq -cn --arg phase "$recovery_phase" \
			'{schema_version:1,repository:"test/repo",active:true,source_pr:101,phase:$phase,
			  tag:(if ($phase == "reserved-authorization-refresh" or $phase == "aggregation-successor-preparing") then null else "v1.2.3" end),
			  operation_token:"token-old"}')
		rc=0
		output=$(AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
			release_lane_merge_guard test/repo 202 main feature/ordinary 2>&1) || rc=$?
		[[ "$rc" -eq 0 && -z "$output" ]] || return 1
		rc=0
		AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
			release_lane_merge_guard test/repo 303 main chore/release-v1.2.3-provenance \
			>/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 0 ]] || return 1
		rc=0
		AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
			release_lane_merge_guard test/repo 404 main release/aggregate-recovery \
			>/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 0 ]] || return 1
	done
	state='{"schema_version":1,"repository":"test/repo","active":false,"source_pr":101,"phase":"terminal","tag":"v1.2.3","operation_token":"token-old","terminal_receipt":"superseded"}'
	AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
		release_lane_merge_guard test/repo 202 main feature/ordinary || return 1
	return 0
)

run_merge_guard_api_uncertainty_test() (
	release_lane_read() { return 1; }
	if ! AIDEVOPS_RELEASE_LANE_COORDINATED_REPO=test/repo \
		release_lane_merge_guard test/repo 202 main feature/ordinary >/dev/null 2>&1; then
		return 1
	fi
	return 0
)

run_http_classification_test() (
	local mode="missing"
	local rc=0
	local output="" operation=""
	local retry_at="" RELEASE_LANE_DEFER_BOUND=300 RELEASE_LANE_DEFER_MAX=3
	retry_at=$(date +%s) || return 1
	retry_at=$((retry_at + 60))
	sleep() { printf 'unexpected cooldown wait\n' >&2; return 0; }
	gh() {
		if [[ " $* " != *" --include "* ]]; then
			return 1
		fi
		case "$mode" in
		missing) printf 'HTTP/2.0 404 Not Found\n\n' ;;
		unauthorized) printf 'HTTP/2.0 401 Unauthorized\n\n' ;;
		stderr-missing) printf 'gh: Not Found (HTTP 404)\n' >&2 ;;
		stderr-unauthorized) printf 'gh: Bad credentials (HTTP 401)\n' >&2 ;;
		stderr-forbidden) printf 'gh: Forbidden (HTTP 403)\n' >&2 ;;
		stderr-reflected-status) printf 'gh: message includes (HTTP 404) (HTTP 403)\n' >&2 ;;
		stderr-untrusted-status) printf 'diagnostic: mentions (HTTP 404)\n' >&2 ;;
		stderr-server-error) printf 'gh: Service Unavailable (HTTP 503)\n' >&2 ;;
		cooldown) printf '[gh-cooldown] secondary-rate-limit active=true skip=read\n' >&2 ;;
		primary-cooldown)
			printf '[gh-cooldown] primary-core active=true retry_at=%s\n' "$retry_at" >&2
			printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at=%s resource=core\n' "$retry_at" >&2
			;;
		quota) printf 'gh: API rate limit exceeded SECRET_BODY (HTTP 403)\n' >&2 ;;
		headers) printf 'HTTP/2.0 403 Forbidden\nX-RateLimit-Remaining: 0\nX-RateLimit-Reset: 1900000000\n\nSECRET_BODY\n' ;;
		secondary) printf 'HTTP/2.0 429 Too Many Requests\nRetry-After: 60\n\nSECRET_BODY\n' ;;
		unknown) printf 'gh: connection unavailable\n' >&2 ;;
		*) return 1 ;;
		esac
		return 1
	}
	_release_lane_remote_head test/repo >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 2 ]] || return 1
	mode="unauthorized"
	rc=0
	_release_lane_remote_head test/repo >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 1 ]] || return 1
	mode="stderr-missing"
	rc=0
	_release_lane_remote_head test/repo >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 2 ]] || return 1
	for mode in stderr-unauthorized stderr-forbidden stderr-reflected-status stderr-untrusted-status unknown; do
		rc=0
		_release_lane_remote_head test/repo >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 1 ]] || return 1
	done
	mode="stderr-server-error"
	rc=0
	_release_lane_remote_head test/repo >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 75 ]] || return 1
	for mode in cooldown primary-cooldown quota headers secondary; do
		for operation in head read write; do
			rc=0
			case "$operation" in
			head) output=$(_release_lane_remote_head test/repo 2>&1) || rc=$? ;;
			read) output=$(_release_lane_api state-read true --include test/endpoint 2>&1) || rc=$? ;;
			write) output=$(_release_lane_api ref-update false --include test/endpoint 2>&1) || rc=$? ;;
			esac
			[[ "$rc" -eq 76 && "$output" == *"rate_limited=true"* &&
				"$output" == *"GitHub API quota exhausted; rerun after"* &&
				"$output" != *"SECRET_BODY"* && "$output" != *"retryable=false"* ]] || return 1
			if [[ "$mode" == "headers" ]]; then
				[[ "$output" == *"retry_after=1900000000"* ]] || return 1
			elif [[ "$mode" == "primary-cooldown" ]]; then
				[[ "$output" == *"retry_after=$retry_at"* &&
					"$output" != *"unexpected cooldown wait"* ]] || return 1
			fi
		done
	done
	# Quota on the first request must stop without issuing a second request.
	gh() {
		[[ " $* " != *" --include "* ]] || return 1
		printf 'gh: API rate limit exceeded (HTTP 403)\n' >&2
		return 1
	}
	rc=0
	output=$(_release_lane_remote_head test/repo 2>&1) || rc=$?
	[[ "$rc" -eq 76 && "$output" == *"rate_limited=true"* ]] || return 1
	return 0
)

run_local_admission_deferral_test() (
	local rc=0 output="" sha="0123456789abcdef0123456789abcdef01234567" counter=""
	counter=$(mktemp) || return 1
	printf '0' >"$counter"
	sleep() { return 0; }
	gh() {
		local n=0
		n=$(<"$counter")
		n=$((n + 1))
		printf '%s' "$n" >"$counter"
		if [[ "$n" -eq 1 ]]; then
			printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s reason="pacing"\n' "$(date +%s)" >&2
			return 1
		fi
		printf '%s\n' "$sha"
		return 0
	}
	output=$(_release_lane_remote_head test/repo 2>/dev/null) || rc=1
	[[ "$rc" -eq 0 && "$output" == "$sha" && "$(<"$counter")" == "2" ]] || { rm -f "$counter"; return 1; }
	# Reads through the API wrapper wait and retry.
	printf '0' >"$counter"
	output=$(_release_lane_api state-read true test/endpoint 2>/dev/null) || rc=1
	[[ "$rc" -eq 0 && "$output" == "$sha" && "$(<"$counter")" == "2" ]] || { rm -f "$counter"; return 1; }
	# Mutations are never retried on a deferral.
	printf '0' >"$counter"
	_release_lane_api ref-update false --method PATCH test/endpoint >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 1 && "$(<"$counter")" == "1" ]] || { rm -f "$counter"; return 1; }
	rm -f "$counter"
	return 0
)

run_reconcile_quota_test() (
	# Source the production caller through its existing help-only entry point.
	# shellcheck source=../full-loop-release-helper.sh
	source "${SCRIPT_DIR}/full-loop-release-helper.sh" help >/dev/null || return 1
	# Earlier ownership cases replace release_lane_read; restore production code
	# within this subshell before exercising the real caller and transport path.
	unset _AIDEVOPS_RELEASE_LANE_LOADED
	# shellcheck source=../release-lane-helper.sh
	source "${SCRIPT_DIR}/release-lane-helper.sh" || return 1
	local mode="quota" output="" rc=0
	_full_loop_resolve_repo() {
		printf 'test/repo\n'
		return 0
	}
	gh() {
		case "$mode" in
		quota) printf 'gh: API rate limit exceeded PRIVATE_BODY (HTTP 403)\n' >&2 ;;
		cooldown) printf '[gh-cooldown] primary-core active=true retry_at=1900000000\n' >&2 ;;
		permission) printf 'gh: Forbidden PRIVATE_BODY (HTTP 403)\n' >&2 ;;
		esac
		return 1
	}
	for mode in quota cooldown permission; do
		rc=0
		output=$(_full_loop_release_existing_with_lane reconcile 101 2>&1) || rc=$?
		[[ "$output" != *"PRIVATE_BODY"* ]] || return 1
		if [[ "$mode" == "permission" ]]; then
			[[ "$rc" -eq 1 && "$output" == *"retryable=false"* &&
				"$output" == *"Cannot verify repository release lane"* ]] || return 1
		else
			[[ "$rc" -eq 76 && "$output" == *"GitHub API quota exhausted"* &&
				"$output" != *"Cannot verify repository release lane"* ]] || return 1
		fi
	done
	return 0
)

run_legacy_and_api_failure_test() (
	local mode="absent"
	local output=""
	local rc=0
	release_lane_read() {
		[[ "$mode" == "absent" ]] && return 2
		return 1
	}
	release_lane_update_if_owned test/repo 101 exact-tag-deployment v1.2.3 || return 1
	mode="failure"
	rm -f "$(_release_lane_cache_path test/repo)"
	output=$(release_lane_setup_guard test/repo 2>&1) || rc=$?
	[[ "$rc" -eq 0 && "$output" == *"continuing generic setup"* ]] || return 1
	rc=0
	output=$(AIDEVOPS_RELEASE_LANE_SOURCE_PR=101 AIDEVOPS_RELEASE_LANE_TAG=v1.2.3 \
		release_lane_setup_guard test/repo 2>&1) || rc=$?
	[[ "$rc" -eq 75 && "$output" == *"exact-tag setup deployment is blocked"* ]]
	return $?
)

run_setup_guard_cache_fallback_test() (
	local cache_path=""
	local output=""
	local rc=0
	release_lane_read() { return 1; }
	cache_path=$(_release_lane_cache_path test/repo) || return 1
	mkdir -p "${cache_path%/*}"
	printf '%s\n' '{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"exact-tag-deployment","tag":"v1.2.3","updated_at":"2026-09-20T00:00:00Z","operation_token":"token-old"}' >"$cache_path"
	release_lane_setup_guard test/repo >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 75 ]] || return 1
	rc=0
	output=$(AIDEVOPS_RELEASE_LANE_SOURCE_PR=101 AIDEVOPS_RELEASE_LANE_TAG=v1.2.3 \
		release_lane_setup_guard test/repo 2>&1) || rc=$?
	[[ "$rc" -eq 75 && "$output" == *"exact-tag setup deployment is blocked"* ]] || return 1
	printf '%s\n' '{"schema_version":1,"repository":"wrong/repo","active":true}' >"$cache_path"
	rc=0
	output=$(release_lane_setup_guard test/repo 2>&1) || rc=$?
	[[ "$rc" -eq 0 && "$output" == *"continuing generic setup"* ]]
	return $?
)

run_default_stale_boundary_and_fencing_test() (
	local original_state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"reserved","tag":null,"updated_at":"2020-01-01T00:00:00Z","operation_token":"token-old","terminal_receipt":null,"reservation_contract":"fenced-prepublication/v1"}'
	local state="$original_state"
	local written=""
	export AIDEVOPS_TEST_NOW_EPOCH=1000000299
	local writes=0
	date() {
		if [[ "${1:-}" == "-u" && "${2:-}" == "-d" ]]; then
			printf '%s\n' 1000000000
		elif [[ "${1:-}" == "+%s" ]]; then
			printf '%s\n' "$AIDEVOPS_TEST_NOW_EPOCH"
		else
			command date "$@"
		fi
		return 0
	}
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		written="$state_json"
		[[ "$repo" == "test/repo" && "$expected_head" == "1111111111111111111111111111111111111111" ]] || return 1
		state="$state_json"
		writes=$((writes + 1))
		return 0
	}
	release_lane_acquire test/repo 101 101 >/dev/null || return 1
	[[ "$_AIDEVOPS_RELEASE_LANE_RESULT" == "adopted" && "$writes" -eq 0 &&
		"$_AIDEVOPS_RELEASE_LANE_TOKEN" == "token-old" ]] || return 1
	AIDEVOPS_TEST_NOW_EPOCH=1000000300
	release_lane_acquire test/repo 101 101 >/dev/null || return 1
	[[ "$_AIDEVOPS_RELEASE_LANE_RESULT" == "acquired" && "$(jq -r '.phase' <<<"$written")" == "reserved" &&
	"$(jq -r '.operation_token' <<<"$written")" != "token-old" && "$writes" -eq 1 ]] || return 1
	jq -e '.reservation_contract == null
		and .reservation_contract_reclaim.type == "same-source-reclaim/v1"
		and .reservation_contract_reclaim.prior_contract == "fenced-prepublication/v1"
		and .reservation_contract_reclaim.previous_head == "1111111111111111111111111111111111111111"' \
		<<<"$written" >/dev/null || return 1
	_AIDEVOPS_RELEASE_LANE_TOKEN="token-old"
	state=$(jq -c '.updated_at="2020-01-01T00:00:00Z"' <<<"$written") || return 1
	_release_lane_executor_observe() { printf '{"state":"dead"}\n'; }
	release_lane_acquire test/repo 101 101 >/dev/null || return 1
	[[ "$writes" -eq 2 ]] || return 1
	jq -e '.reservation_contract_reclaim.type == "same-source-reclaim/v1"
		and .reservation_contract_reclaim.previous_head == "1111111111111111111111111111111111111111"' \
		<<<"$written" >/dev/null || return 1
	_AIDEVOPS_RELEASE_LANE_TOKEN="token-old"
	if release_lane_update test/repo 101 preparing; then
		return 1
	fi
	return 0
)

run_stale_reclamation_guard_test() (
	local base_state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"reserved","tag":null,"updated_at":"2020-01-01T00:00:00Z","operation_token":"token-old","terminal_receipt":null}'
	local state="$base_state"
	date() {
		if [[ "${1:-}" == "-u" && "${2:-}" == "-d" ]]; then
			printf '%s\n' 1000000000
		elif [[ "${1:-}" == "+%s" ]]; then
			printf '%s\n' 1000000300
		else
			command date "$@"
		fi
		return 0
	}
	state=$(jq -c '.phase="preparing"' <<<"$base_state") || return 1
	if _release_lane_stale_prepublication "$state"; then return 1; fi
	state=$(jq -c '.tag="v1.2.3"' <<<"$base_state") || return 1
	if _release_lane_stale_prepublication "$state"; then return 1; fi
	state=$(jq -c '.terminal_receipt={status:"published"}' <<<"$base_state") || return 1
	if _release_lane_stale_prepublication "$state"; then return 1; fi
	return 0
)

run_aggregate_recovery_rotation_test() (
	local state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101","phase":"remote-publication","tag":"v1.2.3","updated_at":"2026-08-09T00:00:00Z","operation_token":"token-old"}'
	local old_state="$state"
	local first_recovery_token=""
	local refresh_token=""
	local initial_authorization='101@1111111111111111111111111111111111111111'
	local initial_expanded='101@1111111111111111111111111111111111111111,102@2222222222222222222222222222222222222222'
	local refreshed_expanded=""
	local claimed_state=""
	local write_mode="success"
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		[[ "$repo" == "test/repo" && "$expected_head" == "1111111111111111111111111111111111111111" ]] || return 1
		state="$state_json"
		[[ "$write_mode" == "success" ]] || return 1
		return 0
	}
	write_mode="ambiguous"
	release_lane_begin_aggregate_recovery test/repo 101 v1.2.3 101 \
		"$initial_authorization" "$initial_expanded" \
		3333333333333333333333333333333333333333 || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "aggregation-recovery-refresh" &&
	"$(jq -r '.expected_sources' <<<"$state")" == "$initial_expanded" &&
	"$(jq -r '.operation_token' <<<"$state")" != "token-old" &&
	"$(jq -r '.aggregate_recovery.provisional_tag_object' <<<"$state")" == 3333333333333333333333333333333333333333 &&
	"$(jq -r '.aggregate_recovery.refresh.previous_expected_sources' <<<"$state")" == "$initial_authorization" &&
	"$(jq -r '.aggregate_recovery.refresh.pending_expected_sources' <<<"$state")" == "$initial_expanded" &&
	"$(jq -c '.aggregate_recovery.previous_state' <<<"$state")" == "$old_state" ]] || return 1
	release_lane_finish_aggregate_refresh test/repo 101 v1.2.3 "$initial_authorization" \
		"$initial_expanded" 3333333333333333333333333333333333333333 || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "aggregation-recovery" &&
	"$(jq -r '.aggregate_recovery.refresh // empty' <<<"$state")" == "" ]] || return 1
	first_recovery_token=$(jq -r '.operation_token' <<<"$state") || return 1
	refreshed_expanded="${initial_expanded},103@4444444444444444444444444444444444444444"
	write_mode="ambiguous"
	release_lane_begin_aggregate_refresh test/repo 101 v1.2.3 "$initial_expanded" \
		"$refreshed_expanded" 3333333333333333333333333333333333333333 || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "aggregation-recovery-refresh" &&
	"$(jq -r '.expected_sources' <<<"$state")" == "$refreshed_expanded" &&
	"$(jq -r '.operation_token' <<<"$state")" != "$first_recovery_token" &&
	"$(jq -c '.aggregate_recovery.previous_state' <<<"$state")" == "$old_state" &&
	"$(jq -r '.aggregate_recovery.refresh.previous_expected_sources' <<<"$state")" == "$initial_expanded" &&
	"$(jq -r '.aggregate_recovery.refresh.pending_expected_sources' <<<"$state")" == "$refreshed_expanded" &&
	"$(jq -r '.aggregate_recovery.provisional_tag_object' <<<"$state")" == 3333333333333333333333333333333333333333 ]] || return 1
	refresh_token=$(jq -r '.operation_token' <<<"$state") || return 1
	write_mode="ambiguous"
	release_lane_finish_aggregate_refresh test/repo 101 v1.2.3 "$initial_expanded" \
		"$refreshed_expanded" 3333333333333333333333333333333333333333 || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "aggregation-recovery" &&
	"$(jq -r '.operation_token' <<<"$state")" == "$refresh_token" &&
	"$(jq -r '.expected_sources' <<<"$state")" == "$refreshed_expanded" &&
	"$(jq -r '.aggregate_recovery.refresh // empty' <<<"$state")" == "" &&
	"$(jq -c '.aggregate_recovery.previous_state' <<<"$state")" == "$old_state" ]] || return 1
	write_mode="ambiguous"
	release_lane_claim_aggregate_publication test/repo 101 v1.2.3 "$refreshed_expanded" || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "aggregate-publication-committing" &&
	"$(jq -r '.operation_token' <<<"$state")" == "$refresh_token" ]] || return 1
	release_lane_verify_aggregate_publication test/repo 101 v1.2.3 "$refreshed_expanded" || return 1
	claimed_state="$state"
	state=$(jq -c '.operation_token="lane-rotated"' <<<"$state") || return 1
	if release_lane_verify_aggregate_publication test/repo 101 v1.2.3 "$refreshed_expanded"; then
		return 1
	fi
	state="$claimed_state"
	write_mode="success"
	release_lane_restore_aggregate_recovery test/repo 101 "$old_state" || return 1
	[[ "$state" == "$old_state" ]]
	return $?
)

run_aggregate_recovery_rejection_test() (
	local state_mode="competing"
	release_lane_read() {
		if [[ "$state_mode" == "terminal" ]]; then
			_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101","phase":"remote-publication","tag":"v1.2.3","updated_at":"2026-08-09T00:00:00Z","operation_token":"token-old","terminal_receipt":{"status":"published"}}'
		else
			_AIDEVOPS_RELEASE_LANE_JSON='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":202,"expected_sources":"202","phase":"remote-publication","tag":"v1.2.3","updated_at":"2026-08-09T00:00:00Z","operation_token":"token-old"}'
		fi
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	if release_lane_begin_aggregate_recovery test/repo 101 v1.2.3 101 \
		'101@1111111111111111111111111111111111111111' \
		'101@1111111111111111111111111111111111111111' \
		3333333333333333333333333333333333333333; then
		return 1
	fi
	state_mode="terminal"
	if release_lane_begin_aggregate_recovery test/repo 101 v1.2.3 101 \
		'101@1111111111111111111111111111111111111111' \
		'101@1111111111111111111111111111111111111111' \
		3333333333333333333333333333333333333333; then
		return 1
	fi
	return 0
)

run_reserved_aggregate_authorization_test() (
	local old_state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101","phase":"reserved","tag":null,"updated_at":"2026-08-09T00:00:00Z","operation_token":"token-owned","terminal_receipt":null}'
	local state="$old_state"
	local expanded='101@1111111111111111111111111111111111111111,102@2222222222222222222222222222222222222222'
	local write_conflict=false
	local first_token=""
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		[[ "$repo" == "test/repo" && "$expected_head" == "1111111111111111111111111111111111111111" ]] || return 1
		[[ "$write_conflict" == "false" ]] || return 2
		state="$state_json"
		return 0
	}
	_AIDEVOPS_RELEASE_LANE_TOKEN="token-owned"
	release_lane_expand_reserved_authorization test/repo 101 \
		'101' "$expanded" || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "reserved-authorization-refresh" &&
	"$(jq -r '.expected_sources' <<<"$state")" == "$expanded" &&
	"$(jq -r '.operation_token' <<<"$state")" != "token-owned" &&
	"$(jq -r '.reserved_authorization_refresh.previous_expected_sources' <<<"$state")" == "101" &&
	"$(jq -r '.reserved_authorization_refresh.pending_expected_sources' <<<"$state")" == "$expanded" &&
	"$(jq -c '.reserved_authorization_refresh.previous_state' <<<"$state")" == "$old_state" ]] || return 1
	first_token=$(jq -r '.operation_token' <<<"$state") || return 1
	_AIDEVOPS_RELEASE_LANE_TOKEN="token-owned"
	release_lane_expand_reserved_authorization test/repo 101 '101' "$expanded" || return 1
	[[ "$_AIDEVOPS_RELEASE_LANE_TOKEN" == "$first_token" ]] || return 1
	release_lane_finish_reserved_authorization test/repo 101 '101' "$expanded" || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "reserved" &&
	"$(jq -r '.expected_sources' <<<"$state")" == "$expanded" &&
	"$(jq -r '.reserved_authorization_refresh // empty' <<<"$state")" == "" ]] || return 1
	state="$old_state"
	_AIDEVOPS_RELEASE_LANE_TOKEN="token-owned"
	release_lane_expand_reserved_authorization test/repo 101 '101' "$expanded" || return 1
	release_lane_restore_reserved_authorization test/repo 101 "$expanded" "$old_state" || return 1
	[[ "$state" == "$old_state" ]] || return 1
	write_conflict=true
	if release_lane_expand_reserved_authorization test/repo 101 '101' "$expanded"; then
		return 1
	fi
	[[ "$state" == "$old_state" ]] || return 1
	write_conflict=false
	state=$(jq -c '.tag="v1.2.3"' <<<"$old_state") || return 1
	if release_lane_expand_reserved_authorization test/repo 101 \
		'101' "$expanded"; then
		return 1
	fi
	state=$(jq -c '.tag=null | .terminal_receipt={status:"published"}' <<<"$old_state") || return 1
	if release_lane_expand_reserved_authorization test/repo 101 \
		'101' "$expanded"; then
		return 1
	fi
	return 0
)

run_failed_prepublication_reopen_test() (
	local previous='101@1111111111111111111111111111111111111111'
	local failed_merge=2222222222222222222222222222222222222222
	local attempted_tag=v1.2.3
	local original_state=""
	local state=""
	local write_mode="ambiguous"
	local recovered_token=""
	original_state=$(jq -cn --arg expected "$previous" '
		{schema_version:1,repository:"test/repo",active:true,source_pr:101,
		 expected_sources:$expected,phase:"reconcile-required",tag:null,
		 updated_at:"2026-08-24T02:01:43Z",owner:"process-old",
		 operation_token:"token-owned",terminal_receipt:null}
	') || return 1
	state="$original_state"
	# GH#41597: a reopen transfers the token, so the executor identity must move
	# with it; otherwise own-host recovery can observe a live retry as dead.
	_release_lane_executor_capture() { printf '{"host_id":"local","pid":99,"started_at":"new"}\n'; }
	original_state=$(jq -c '.executor={host_id:"local",pid:11,started_at:"old"}' <<<"$original_state") || return 1
	state="$original_state"
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		[[ "$repo" == "test/repo" && "$expected_head" == "1111111111111111111111111111111111111111" ]] || return 1
		if [[ "$write_mode" == "conflict" ]]; then
			return 2
		fi
		state="$state_json"
		[[ "$write_mode" == "success" ]] && return 0
		return 2
	}
	_AIDEVOPS_RELEASE_LANE_TOKEN=token-owned
	release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null || return 1
	recovered_token=$(jq -er '.operation_token' <<<"$state") || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "reserved" && "$recovered_token" != "token-owned" &&
	"$_AIDEVOPS_RELEASE_LANE_TOKEN" == "$recovered_token" &&
	"$(jq -r '.prepublication_recovery.previous_phase' <<<"$state")" == "reconcile-required" &&
	"$(jq -r '.prepublication_recovery.previous_updated_at' <<<"$state")" == "2026-08-24T02:01:43Z" &&
	"$(jq -r '.prepublication_recovery.failed_source_pr' <<<"$state")" == "99" &&
	"$(jq -r '.prepublication_recovery.failed_source_merge' <<<"$state")" == "$failed_merge" &&
	"$(jq -r '.prepublication_recovery.attempted_tag' <<<"$state")" == "$attempted_tag" ]] || return 1
	[[ "$(jq -c '.executor' <<<"$state")" == '{"host_id":"local","pid":99,"started_at":"new"}' ]] || return 1
	state="$original_state"
	write_mode=conflict
	_AIDEVOPS_RELEASE_LANE_TOKEN=token-owned
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null 2>&1; then
		return 1
	fi
	[[ "$state" == "$original_state" ]] || return 1
	write_mode=success
	_AIDEVOPS_RELEASE_LANE_TOKEN=stale-token
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null 2>&1; then
		return 1
	fi
	_AIDEVOPS_RELEASE_LANE_TOKEN=token-owned
	state=$(jq -c '.tag="v1.2.3"' <<<"$original_state") || return 1
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null 2>&1; then
		return 1
	fi
	state=$(jq -c '.tag=null | .terminal_receipt="published"' <<<"$original_state") || return 1
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null 2>&1; then
		return 1
	fi
	state=$(jq -c '.terminal_receipt=null | .phase="preparing"' <<<"$original_state") || return 1
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null 2>&1; then
		return 1
	fi
	state="$original_state"
	_AIDEVOPS_RELEASE_LANE_TOKEN=token-owned
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "" \
		>/dev/null 2>&1; then
		return 1
	fi
	if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" v1.2 \
		>/dev/null 2>&1; then
		return 1
	fi
	return 0
)

run_failed_prepublication_resume_guard_test() (
	local previous='101@1111111111111111111111111111111111111111'
	local failed_merge=2222222222222222222222222222222222222222
	local attempted_tag=v1.2.3
	local recovered_at=2026-08-24T02:02:00Z
	local expanded='101@1111111111111111111111111111111111111111,102@2222222222222222222222222222222222222222'
	local state=""
	local resumed_token=""
	local stale_state=""
	local write_mode=ambiguous
	state=$(jq -cn --arg expected "$previous" --arg failed_merge "$failed_merge" \
		--arg attempted_tag "$attempted_tag" --arg recovered_at "$recovered_at" '
		{schema_version:1,repository:"test/repo",active:true,source_pr:101,
		 expected_sources:$expected,phase:"reserved",tag:null,
		 updated_at:"2026-08-24T02:02:00Z",owner:"process-recovered",
		 operation_token:"token-recovered",terminal_receipt:null,
			 prepublication_recovery:{previous_phase:"reconcile-required",
		  previous_updated_at:"2026-08-24T02:01:43Z",failed_source_pr:99,
		  failed_source_merge:$failed_merge,attempted_tag:$attempted_tag,recovered_at:$recovered_at}}
	') || return 1
	state=$(jq -c --arg expected "$previous" '
		.prepublication_recovery.failed_expected_sources=$expected
		| .prepublication_recovery.current_expected_sources=$expected
	' <<<"$state") || return 1
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		[[ "$repo" == "test/repo" && "$expected_head" == "1111111111111111111111111111111111111111" ]] || return 1
		state="$state_json"
		[[ "$write_mode" == "success" ]] && return 0
		return 2
	}
	_AIDEVOPS_RELEASE_LANE_TOKEN=token-recovered
	release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null || return 1
	resumed_token=$(jq -er '.operation_token' <<<"$state") || return 1
	[[ "$resumed_token" != "token-recovered" && "$_AIDEVOPS_RELEASE_LANE_TOKEN" == "$resumed_token" &&
		"$(jq -r '.prepublication_recovery.recovered_at' <<<"$state")" == "$recovered_at" &&
		-n "$(jq -r '.prepublication_recovery.revalidated_at // ""' <<<"$state")" ]] || return 1
	stale_state=$(jq -c '.updated_at="2020-01-01T00:00:00Z"' <<<"$state") || return 1
	export AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1
	if _release_lane_stale_prepublication "$stale_state"; then
		return 1
	fi
	release_lane_expand_reserved_authorization test/repo 101 "$previous" "$expanded" || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "reserved-authorization-refresh" &&
	"$(jq -r '.prepublication_recovery.current_expected_sources' <<<"$state")" == "$expanded" ]] || return 1
	resumed_token="$_AIDEVOPS_RELEASE_LANE_TOKEN"
	release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null || return 1
	[[ "$(jq -r '.phase' <<<"$state")" == "reserved-authorization-refresh" &&
	"$_AIDEVOPS_RELEASE_LANE_TOKEN" != "$resumed_token" ]] || return 1
	release_lane_finish_reserved_authorization test/repo 101 "$previous" "$expanded" || return 1
	write_mode=success
	release_lane_update test/repo 101 preparing || return 1
	jq -e '.phase == "preparing" and ((.prepublication_recovery // null) == null)' \
		<<<"$state" >/dev/null || return 1
	return 0
)

# GH#41636: the fenced launcher records .tag at its publication claim, so a
# version-manager failure before tagging leaves reconcile-required with a tag.
run_failed_fenced_claim_reopen_test() (
	local previous='101@1111111111111111111111111111111111111111'
	local failed_merge=2222222222222222222222222222222222222222
	local attempted_tag=v1.2.3
	local original_state=""
	local state=""
	local mutation=""
	original_state=$(jq -cn --arg expected "$previous" --arg tag "$attempted_tag" '
		{schema_version:1,repository:"test/repo",active:true,source_pr:101,
		 expected_sources:$expected,phase:"reconcile-required",tag:$tag,intended_tag:$tag,
		 preparing_contract:"fenced-preparing/v1",reservation_contract:"fenced-prepublication/v1",
		 updated_at:"2026-08-24T02:01:43Z",owner:"process-old",
		 operation_token:"lane-fenced-old",terminal_receipt:null}
	') || return 1
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		state="$2"
		return 0
	}
	[[ "$(release_lane_failed_fenced_claim_tag "$original_state")" == "$attempted_tag" ]] || return 1
	state="$original_state"
	_AIDEVOPS_RELEASE_LANE_TOKEN="lane-fenced-old"
	release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" "$attempted_tag" \
		>/dev/null || return 1
	jq -e --arg tag "$attempted_tag" '
		.phase == "reserved" and .tag == null and .operation_token != "lane-fenced-old"
		and ((.intended_tag // null) == null) and ((.preparing_contract // null) == null)
		and .reservation_contract == "fenced-prepublication/v1"
		and .prepublication_recovery.attempted_tag == $tag
		and .prepublication_recovery.fenced_claim_tag == $tag
	' <<<"$state" >/dev/null || return 1
	# The reopened lane must satisfy the next launcher arm precondition.
	release_lane_update test/repo 101 preparing || return 1
	jq -e '.phase == "preparing" and .tag == null' <<<"$state" >/dev/null || return 1
	# Any deviation from the exact claimed-then-failed shape still refuses.
	for mutation in '.intended_tag="v1.2.4"' 'del(.intended_tag)' 'del(.preparing_contract)' \
		'.preparing_contract="other/v1"' '.tag="v1.2.4" | .intended_tag="v1.2.4"' \
		'.phase="publication-committing"' '.prepublication_recovery={}' '.operation_token="lane-other"'; do
		state=$(jq -c "$mutation" <<<"$original_state") || return 1
		_AIDEVOPS_RELEASE_LANE_TOKEN="lane-fenced-old"
		if release_lane_reopen_failed_prepublication test/repo 101 "$previous" 99 "$failed_merge" \
			"$attempted_tag" >/dev/null 2>&1; then
			printf 'fenced claim reopen accepted mutation: %s\n' "$mutation" >&2
			return 1
		fi
	done
	return 0
)

# GH#41643: a quota 403 can lose the parent's reconcile-required write, leaving
# the claim in publication-committing. Replay it only with post-claim evidence.
run_lost_failure_transition_replay_test() (
	local claim_state=""
	local evidence=""
	local state=""
	local mutation=""
	local executor_state="dead"
	local writes=0
	local rc=0
	claim_state=$(jq -cn '
		{schema_version:1,repository:"test/repo",active:true,source_pr:101,
		 expected_sources:"101@1111111111111111111111111111111111111111",
		 phase:"publication-committing",tag:"v1.2.3",intended_tag:"v1.2.3",
		 preparing_contract:"fenced-preparing/v1",reservation_contract:"fenced-prepublication/v1",
		 updated_at:"2026-12-06T06:00:40Z",owner:"process-old",operation_token:"lane-claim",
		 executor:{host_id:"local",pid:42,started_at:"old"},terminal_receipt:null}
	') || return 1
	evidence='{"schema_version":1,"status":"failed","repository":"test/repo","requested_pr":101,"attempted_tag":"v1.2.3","release_type":"patch","recorded_at":"2026-12-06T06:04:24Z"}'
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		state="$2"
		writes=$((writes + 1))
		return 0
	}
	_release_lane_executor_observe() { printf '{"state":"%s"}\n' "$executor_state"; }
	state="$claim_state"
	release_lane_replay_lost_failure_transition test/repo 101 "$evidence" >/dev/null || return 1
	jq -e '.phase == "reconcile-required" and .tag == "v1.2.3" and .intended_tag == "v1.2.3"
		and .operation_token == "lane-claim" and .preparing_contract == "fenced-preparing/v1"
		and .lost_failure_transition.previous_phase == "publication-committing"
		and .lost_failure_transition.previous_updated_at == "2026-12-06T06:00:40Z"
		and .lost_failure_transition.evidence_recorded_at == "2026-12-06T06:04:24Z"' \
		<<<"$state" >/dev/null || return 1
	# The replayed lane is exactly the shape the GH#41636 recovery accepts.
	[[ "$(release_lane_failed_fenced_claim_tag "$state")" == "v1.2.3" ]] || return 1
	# Evidence recorded in the claim's own second still follows it.
	state=$(jq -c '.updated_at="2026-12-06T06:04:24Z"' <<<"$claim_state") || return 1
	release_lane_replay_lost_failure_transition test/repo 101 "$evidence" >/dev/null || return 1
	for mutation in '.updated_at="2026-12-06T06:05:00Z"' '.tag="v1.2.4" | .intended_tag="v1.2.4"' \
		'del(.intended_tag)' 'del(.preparing_contract)' '.phase="reconcile-required"' '.source_pr=102' \
		'.prepublication_recovery={}' '.aggregate_recovery={}' '.terminal_receipt="published"' '.active=false'; do
		state=$(jq -c "$mutation" <<<"$claim_state") || return 1
		writes=0
		rc=0
		release_lane_replay_lost_failure_transition test/repo 101 "$evidence" >/dev/null 2>&1 || rc=$?
		if [[ "$rc" -ne 3 || "$writes" -ne 0 ]]; then
			printf 'lost transition replay accepted lane mutation: %s\n' "$mutation" >&2
			return 1
		fi
	done
	for mutation in '.attempted_tag="v1.2.4"' '.attempted_tag=null' '.requested_pr=102' \
		'.repository="other/repo"' '.status="published"' '.recorded_at="2026-12-06T05:59:59Z"' \
		'.recorded_at="not-a-time"' 'del(.recorded_at)' '[.]'; do
		state="$claim_state"
		writes=0
		rc=0
		release_lane_replay_lost_failure_transition test/repo 101 "$(jq -c "$mutation" <<<"$evidence")" \
			>/dev/null 2>&1 || rc=$?
		if [[ "$rc" -ne 3 || "$writes" -ne 0 ]]; then
			printf 'lost transition replay accepted evidence mutation: %s\n' "$mutation" >&2
			return 1
		fi
	done
	# Only an executor proven dead on this host permits the replay.
	for executor_state in live unknown; do
		state="$claim_state"
		writes=0
		rc=0
		release_lane_replay_lost_failure_transition test/repo 101 "$evidence" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 3 && "$writes" -eq 0 ]] || return 1
	done
	return 0
)

run_aggregate_successor_transaction_test() {
	local state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101@1111111111111111111111111111111111111111","phase":"reserved","tag":null,"operation_token":"lane-old","updated_at":"2026-08-24T00:00:00Z","terminal_receipt":null}'
	local first_token=""
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
		return 0
	}
	_release_lane_write() {
		local repo="$1"
		local state_json="$2"
		local expected_head="$3"
		[[ "$repo" == "test/repo" && "$expected_head" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ]] || return 1
		state="$state_json"
		return 0
	}
	release_lane_begin_aggregate_successor test/repo 202 \
		bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
		'101@1111111111111111111111111111111111111111,203@3333333333333333333333333333333333333333' \
		release/aggregate-successor-202-bbbbbbbbbbbb || return 1
	first_token="$_AIDEVOPS_RELEASE_LANE_TOKEN"
	[[ "$(jq -r '.phase' <<<"$state")" == "aggregation-successor-preparing" ]] || return 1
	release_lane_begin_aggregate_successor test/repo 202 \
		bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
		'101@1111111111111111111111111111111111111111,203@3333333333333333333333333333333333333333' \
		release/aggregate-successor-202-bbbbbbbbbbbb || return 1
	[[ "$_AIDEVOPS_RELEASE_LANE_TOKEN" == "$first_token" ]] || return 1
	if release_lane_begin_aggregate_successor test/repo 202 \
		cccccccccccccccccccccccccccccccccccccccc \
		'101@1111111111111111111111111111111111111111,203@3333333333333333333333333333333333333333' \
		release/aggregate-successor-202-cccccccccccc; then
		return 1
	fi
	release_lane_bind_aggregate_successor_pr test/repo 204 || return 1
	release_lane_finish_aggregate_successor test/repo 204 dddddddddddddddddddddddddddddddddddddddd || return 1
	jq -e --arg token "$first_token" '
		.phase == "reserved" and .operation_token == $token
		and .aggregate_successor.status == "ready" and .aggregate_successor.pr == 204
		and .aggregate_successor.head_sha == "dddddddddddddddddddddddddddddddddddddddd"
		and ((.aggregate_successor.previous_state // null) == null)
	' <<<"$state" >/dev/null
	return $?
}

run_dead_preparing_recovery_test() (
	local expected='101@1111111111111111111111111111111111111111'
	local old_token="token-old"
	local written=""
	local evidence='{"type":"preparing-recovery/v1","attempted_tag":"v1.2.4","expected_sources":"101@1111111111111111111111111111111111111111","worktree_head":"2222222222222222222222222222222222222222","worktree_state":"isolated","surviving_process":"absent","remote_tag":"absent","github_release":"absent","npm":"absent","homebrew":"absent","protected_branch":"absent","checked_at":"2026-09-07T18:00:00Z"}'
	local state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101@1111111111111111111111111111111111111111","phase":"preparing","tag":null,"owner":"process-42","operation_token":"token-old","updated_at":"2020-01-01T00:00:00Z","terminal_receipt":null,"reservation_contract":"fenced-prepublication/v1","executor":{"host_id":"local","pid":42,"started_at":"old"},"snapshot_sha":"2222222222222222222222222222222222222222","snapshot_base":"1111111111111111111111111111111111111111","snapshot_base_tag":"v1.2.3","snapshot_base_object":"3333333333333333333333333333333333333333","snapshot_manifest_bound":true}'
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		return 0
	}
	_release_lane_executor_observe() { printf '{"state":"dead","reason":"process-absent"}\n'; }
	_release_lane_executor_capture() { printf '{"host_id":"local","pid":99,"started_at":"new"}\n'; }
	_release_lane_write() {
		[[ "$1" == "test/repo" && "$3" == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]] || return 1
		written="$2"
		state="$2"
		return 0
	}
	AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null || return 1
	jq -e --arg old "$old_token" '
		.phase == "reserved" and .active == true and .tag == null
		and .operation_token != $old and .executor.pid == 99
		and .preparing_recovery.previous_phase == "preparing"
		and .preparing_recovery.previous_executor.pid == 42
		and .preparing_recovery.attempted_tag == "v1.2.4"
		and .preparing_recovery.evidence.remote_tag == "absent"
	' <<<"$written" >/dev/null
	state=$(jq -c '.phase="preparing" | .updated_at="2020-01-01T00:00:00Z"
		| .executor={host_id:"local",pid:77,started_at:"retry"}' <<<"$state") || return 1
	AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null || return 1
	jq -e '.phase == "reserved" and (.preparing_recovery.revalidations | length) == 1
		and .preparing_recovery.revalidations[0].previous_executor.pid == 77' <<<"$written" >/dev/null
)

run_reclaimed_contract_recovery_test() (
	local expected='101@1111111111111111111111111111111111111111'
	local evidence='{"type":"preparing-recovery/v1","attempted_tag":"v1.2.4","expected_sources":"101@1111111111111111111111111111111111111111","worktree_head":"2222222222222222222222222222222222222222","worktree_state":"isolated","surviving_process":"absent","remote_tag":"absent","github_release":"absent","npm":"absent","homebrew":"absent","protected_branch":"absent","checked_at":"2026-09-07T18:00:00Z"}'
	local base='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101@1111111111111111111111111111111111111111","phase":"preparing","tag":null,"owner":"process-42","operation_token":"token-old","updated_at":"2020-01-01T00:00:00Z","terminal_receipt":null,"executor":{"host_id":"local","pid":42,"started_at":"old"},"snapshot_sha":"2222222222222222222222222222222222222222","snapshot_base":"1111111111111111111111111111111111111111","snapshot_base_tag":"v1.2.3","snapshot_base_object":"3333333333333333333333333333333333333333","snapshot_manifest_bound":true}'
	local ancestor=""
	local state="$base"
	local written=""
	ancestor=$(jq -c '.phase="reserved" | .expected_sources="101"
		| .reservation_contract="fenced-prepublication/v1"
		| .snapshot_manifest_bound=null' <<<"$base") || return 1
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
		return 0
	}
	_release_lane_history_heads() {
		printf '%s\n' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
	}
	_release_lane_state_at_head() {
		[[ "$2" == bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ||
			"$2" == cccccccccccccccccccccccccccccccccccccccc ]] || return 1
		printf '%s\n' "$ancestor"
	}
	_release_lane_executor_observe() { printf '{"state":"dead","reason":"process-absent"}\n'; }
	_release_lane_executor_capture() { printf '{"host_id":"local","pid":99,"started_at":"new"}\n'; }
	_release_lane_write() {
		[[ "$1" == "test/repo" && "$3" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ]] || return 1
		written="$2"
		return 0
	}
	AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null || return 1
	jq -e '
		.phase == "reserved" and .reservation_contract == "fenced-prepublication/v1"
		and .reservation_contract_recovery.type == "same-source-reclaim/v1"
		and .reservation_contract_recovery.ancestor_head == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
		and .preparing_recovery.attempted_tag == "v1.2.4"
	' <<<"$written" >/dev/null || return 1
	state=$(jq -c '.reservation_contract_reclaim={type:"same-source-reclaim/v1",
		prior_contract:"fenced-prepublication/v1",previous_head:("c" * 40)}' <<<"$base") || return 1
	AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null || return 1
	jq -e '.reservation_contract == "fenced-prepublication/v1"
		and .reservation_contract_recovery.type == "same-source-reclaim/v1"' <<<"$written" >/dev/null
)

run_reclaimed_contract_lineage_refusal_test() (
	local expected='101@1111111111111111111111111111111111111111'
	local evidence='{"type":"preparing-recovery/v1","attempted_tag":"v1.2.4","expected_sources":"101@1111111111111111111111111111111111111111","worktree_head":"2222222222222222222222222222222222222222","worktree_state":"isolated","surviving_process":"absent","remote_tag":"absent","github_release":"absent","npm":"absent","homebrew":"absent","protected_branch":"absent","checked_at":"2026-09-07T18:00:00Z"}'
	local state='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101@1111111111111111111111111111111111111111","phase":"preparing","tag":null,"owner":"process-42","operation_token":"token-old","updated_at":"2020-01-01T00:00:00Z","terminal_receipt":null,"executor":{"host_id":"local","pid":42,"started_at":"old"},"snapshot_sha":"2222222222222222222222222222222222222222","snapshot_base":"1111111111111111111111111111111111111111","snapshot_base_tag":"v1.2.3","snapshot_base_object":"3333333333333333333333333333333333333333","snapshot_manifest_bound":true}'
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
		return 0
	}
	_release_lane_history_heads() { printf '%s\n' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; }
	if AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null 2>&1; then
		return 1
	fi
	state=$(jq -c '.reservation_contract_reclaim={type:"unknown",prior_contract:"fenced-prepublication/v1",
		previous_head:("c" * 40)}' <<<"$state") || return 1
	if AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null 2>&1; then
		return 1
	fi
	state=$(jq -c '.reservation_contract_reclaim={type:"same-source-reclaim/v1",
		prior_contract:"fenced-prepublication/v1",previous_head:("c" * 40)}' <<<"$state") || return 1
	_release_lane_state_at_head() {
		jq -c '.snapshot_sha=("4" * 40) | .reservation_contract="fenced-prepublication/v1"' <<<"$state"
	}
	if AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null 2>&1; then
		return 1
	fi
	return 0
)

run_dead_preparing_refusal_test() (
	local expected='101@1111111111111111111111111111111111111111'
	local evidence='{"type":"preparing-recovery/v1","attempted_tag":"v1.2.4","expected_sources":"101@1111111111111111111111111111111111111111","worktree_head":"2222222222222222222222222222222222222222","worktree_state":"isolated","surviving_process":"absent","remote_tag":"absent","github_release":"absent","npm":"absent","homebrew":"absent","protected_branch":"absent","checked_at":"2026-09-07T18:00:00Z"}'
	local base='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101@1111111111111111111111111111111111111111","phase":"preparing","tag":null,"owner":"process-42","operation_token":"token-old","updated_at":"2020-01-01T00:00:00Z","terminal_receipt":null,"reservation_contract":"fenced-prepublication/v1","executor":{"host_id":"local","pid":42,"started_at":"old"},"snapshot_sha":"2222222222222222222222222222222222222222","snapshot_base":"1111111111111111111111111111111111111111","snapshot_base_tag":"v1.2.3","snapshot_base_object":"3333333333333333333333333333333333333333","snapshot_manifest_bound":true}'
	local state=""
	local executor_state="dead"
	local write_rc=0
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$state"
		_AIDEVOPS_RELEASE_LANE_HEAD="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
		return 0
	}
	_release_lane_executor_observe() { printf '{"state":"%s"}\n' "$executor_state"; }
	_release_lane_executor_capture() { printf '{"host_id":"local","pid":99,"started_at":"new"}\n'; }
	_release_lane_write() { return "$write_rc"; }
	_release_lane_history_heads() { return 1; }
	for executor_state in live foreign unknown; do
		state="$base"
		if AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
			release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null 2>&1; then
			return 1
		fi
	done
	executor_state="dead"
	for transform in '.tag="v1.2.4"' '.terminal_receipt="published"' '.phase="remote-publication"' '.preparing_recovery={}' '.snapshot_manifest_bound=false' '.expected_sources="101"'; do
		state=$(jq -c "$transform" <<<"$base") || return 1
		if AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
			release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null 2>&1; then
			return 1
		fi
	done
	state="$base"
	write_rc=2
	if AIDEVOPS_RELEASE_LANE_STALE_SECONDS=1 \
		release_lane_recover_dead_preparing test/repo 101 "$expected" v1.2.4 "$evidence" >/dev/null 2>&1; then
		return 1
	fi
	return 0
)

run_finalize_ref_update_recovery_test() (
	local mode="$1"
	local root="$TEST_ROOT/ref-update-$mode"
	local initial_head="1111111111111111111111111111111111111111"
	local moved_head="2222222222222222222222222222222222222222"
	local commit_head="3333333333333333333333333333333333333333"
	local count=0 rc=0 output=""
	mkdir -p "$root" || return 1
	printf '%s\n' "$initial_head" >"$root/head"
	printf '0\n' >"$root/count"
	jq -cn '{schema_version:1,repository:"test/repo",active:true,source_pr:101,
		phase:"remote-publication",tag:"v1.2.3",operation_token:"lane-test",
		updated_at:"2026-10-23T00:00:00Z"}' >"$root/state" || return 1
	_AIDEVOPS_RELEASE_LANE_TOKEN="lane-test"
	_release_lane_create_commit() {
		local repo="$1" parent="$2" state_json="$3"
		[[ "$repo" == "test/repo" ]] || return 1
		printf '%s\n' "$parent" >"$root/parent"
		printf '%s\n' "$state_json" >"$root/candidate"
		printf '%s\n' "$commit_head"
		return 0
	}
	gh() {
		local command="$1" endpoint="$2"
		local payload="" head="" state=""
		[[ "$command" == "api" ]] || return 1
		case "$endpoint" in
		repos/test/repo/git/ref/heads/aidevops/release-lane)
			IFS= read -r head <"$root/head" || return 1
			printf '%s\n' "$head"
			;;
		repos/test/repo/contents/*)
			IFS= read -r state <"$root/state" || return 1
			printf '%s\n' "$state"
			;;
		repos/test/repo/git/refs/heads/aidevops/release-lane)
			[[ " $* " == *" --method PATCH "* ]] || return 1
			IFS= read -r payload || return 1
			jq -e --arg sha "$commit_head" '.force == false and .sha == $sha' <<<"$payload" >/dev/null || return 1
			IFS= read -r count <"$root/count" || return 1
			count=$((count + 1))
			printf '%s\n' "$count" >"$root/count"
			if [[ "$count" -eq 1 || "$mode" == "persistent" ]]; then
				case "$mode" in
				moved | owner | source)
					printf '%s\n' "$moved_head" >"$root/head"
					state=$(jq -c --arg mode "$mode" '.concurrent_evidence="preserved"
						| if $mode == "owner" then .operation_token="lane-other"
						  elif $mode == "source" then .source_pr=202 else . end' "$root/state") || return 1
					printf '%s\n' "$state" >"$root/state"
					;;
				forbidden)
					printf 'gh: Forbidden PRIVATE_BODY (HTTP 403)\n' >&2
					return 1
					;;
				quota)
					printf 'gh: API rate limit exceeded PRIVATE_BODY (HTTP 403)\n' >&2
					return 1
					;;
				server)
					printf 'gh: Service Unavailable PRIVATE_BODY (HTTP 503)\n' >&2
					return 1
					;;
				esac
				printf 'gh: Reference update rejected PRIVATE_BODY (HTTP 422)\n' >&2
				return 1
			fi
			IFS= read -r state <"$root/candidate" || return 1
			printf '%s\n' "$state" >"$root/state"
			printf '%s\n' "$commit_head" >"$root/head"
			;;
		*) return 1 ;;
		esac
		return 0
	}
	output=$(release_lane_finalize test/repo 101 published 2>&1) || rc=$?
	[[ "$output" != *"PRIVATE_BODY"* ]] || return 1
	IFS= read -r count <"$root/count" || return 1
	case "$mode" in
	unchanged | moved)
		[[ "$rc" -eq 0 && "$count" -eq 2 ]] || return 1
		jq -e '.active == false and .phase == "terminal" and .terminal_receipt == "published"' "$root/state" >/dev/null || return 1
		if [[ "$mode" == "moved" ]]; then
			[[ "$(<"$root/parent")" == "$moved_head" ]] || return 1
			jq -e '.concurrent_evidence == "preserved"' "$root/state" >/dev/null || return 1
		fi
		;;
	persistent) [[ "$rc" -eq 2 && "$count" -eq 2 ]] || return 1 ;;
	quota) [[ "$rc" -eq 76 && "$count" -eq 1 ]] || return 1 ;;
	*) [[ "$rc" -ne 0 && "$count" -eq 1 ]] || return 1 ;;
	esac
	if [[ "$rc" -ne 0 ]]; then
		jq -e '.active == true and .phase == "remote-publication"' "$root/state" >/dev/null || return 1
	fi
	return 0
)

run_finalize_idempotent_terminal_test() (
	local terminal='{"schema_version":1,"repository":"test/repo","active":false,"source_pr":101,"phase":"terminal","tag":"v1.2.3","terminal_receipt":"published","operation_token":"token-old"}'
	local active='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"phase":"remote-publication","tag":"v1.2.3","terminal_receipt":null,"operation_token":"token-old"}'
	local remote="$terminal"
	local writes=0
	_AIDEVOPS_RELEASE_LANE_TOKEN="token-old"
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$remote"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	_release_lane_write() {
		writes=$((writes + 1))
		return 2
	}
	# Already terminal for the same source and receipt: no write, success.
	release_lane_finalize test/repo 101 published >/dev/null 2>&1 || return 1
	[[ "$writes" -eq 0 ]] || return 1
	# Write returns 422 (rc 2) but remote became terminal meanwhile: success.
	release_lane_read() {
		if [[ "$writes" -eq 0 ]]; then
			_AIDEVOPS_RELEASE_LANE_JSON="$active"
		else
			_AIDEVOPS_RELEASE_LANE_JSON="$terminal"
		fi
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	release_lane_finalize test/repo 101 published >/dev/null 2>&1 || return 1
	# Write fails and remote is not terminal: still fails.
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$active"
		_AIDEVOPS_RELEASE_LANE_HEAD="1111111111111111111111111111111111111111"
		return 0
	}
	if release_lane_finalize test/repo 101 published >/dev/null 2>&1; then
		return 1
	fi
	return 0
)

# t18896: a live session-bus presence owned by this test shell's PID.
bus_presence() {
	local session_id="$1"
	local handle="$2"
	node --input-type=module -e '
const [storePath, root, id, handle, pid] = process.argv.slice(1);
const bus = await import(storePath);
bus.writePresence(root, { v: bus.BUS_VERSION, session_id: id, pid: Number(pid), start_token: bus.startToken(Number(pid)),
  kind: "tui", messageable: true, repo: "test/repo", worktree: "/w", branch: "main", title: "", issue: null, pr: null,
  status: "idle", handle, last_activity_epoch: Math.floor(Date.now() / 1000) });' \
		"${SCRIPT_DIR}/../plugins/opencode-aidevops/session-bus-store.mjs" "$AIDEVOPS_SESSION_BUS_DIR" "$session_id" "$handle" "$$"
	return $?
}

bus_inbox_count() {
	local session_id="$1"
	local dir="${AIDEVOPS_SESSION_BUS_DIR}/inbox/${session_id}"
	local count=0 file=""
	for file in "$dir"/*-msg_*.json; do
		[[ -f "$file" ]] && count=$((count + 1))
	done
	printf '%s\n' "$count"
	return 0
}

# Advisory owner_session: recorded on acquire, shown on refusal, carried into
# finalize notices; output contract and exit codes match notices off.
run_owner_session_notice_test() (
	export AIDEVOPS_SESSION_BUS_DIR="$TEST_ROOT/bus-owner-session"
	local head="1111111111111111111111111111111111111111"
	local remote='{"schema_version":1,"repository":"test/repo","active":false,"source_pr":101,"phase":"terminal","tag":"v1.2.3","operation_token":"token-old"}'
	local on="" off="" on_rc=0 off_rc=0
	bus_presence ses_ownerA1 repo-owner || return 1
	bus_presence ses_watchA1 repo-watch || return 1
	AIDEVOPS_OPENCODE_SESSION_ID=ses_watchA1 bash "${SCRIPT_DIR}/session-bus-helper.sh" watch-release test/repo >/dev/null || return 1
	release_lane_read() {
		_AIDEVOPS_RELEASE_LANE_JSON="$remote"
		_AIDEVOPS_RELEASE_LANE_HEAD="$head"
		return 0
	}
	_release_lane_write() {
		remote="$2"
		return 0
	}
	AIDEVOPS_OPENCODE_SESSION_ID=ses_ownerA1 release_lane_acquire test/repo 202 202 >/dev/null || return 1
	jq -e '.active == true and .owner_session.session_id == "ses_ownerA1" and (.owner_session.captured_at | type) == "string"' \
		<<<"$remote" >/dev/null || return 1
	# An unsafe session ID is never recorded.
	local acquired="$remote"
	remote=$(jq -c '.active=false' <<<"$acquired")
	AIDEVOPS_OPENCODE_SESSION_ID='bad id;' OPENCODE_SESSION_ID='' release_lane_acquire test/repo 202 202 >/dev/null || return 1
	jq -e '.owner_session == null' <<<"$remote" >/dev/null || return 1
	remote="$acquired"

	on=$(AIDEVOPS_OPENCODE_SESSION_ID=ses_otherA1 release_lane_acquire test/repo 303 303 2>&1) || on_rc=$?
	off=$(AIDEVOPS_RELEASE_NOTICES=false AIDEVOPS_OPENCODE_SESSION_ID=ses_otherA1 release_lane_acquire test/repo 303 303 2>&1) || off_rc=$?
	[[ "$on_rc" -eq 75 && "$off_rc" -eq 75 && "$on" == "$off"* && "$off" != *RELEASE_OWNER_SESSION* ]] || return 1
	[[ "$on" == *"RELEASE_OWNER_SESSION handle=repo-owner status=idle"* &&
		"$on" == *'aidevops sessions ask repo-owner "'* ]] || return 1
	remote=$(jq -c '.owner_session.session_id="ses_goneA1"' <<<"$acquired")
	on=$(release_lane_acquire test/repo 303 303 2>&1) || true
	[[ "$on" == *"RELEASE_OWNER_SESSION session=ses_goneA1 state=not-live"* ]] || return 1

	# Finalize: one info notice to the watcher and to the owner session.
	remote=$(jq -c '.phase="remote-publication" | .tag="v1.2.4"' <<<"$acquired")
	_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -r '.operation_token' <<<"$remote")
	off=$(AIDEVOPS_RELEASE_NOTICES=false release_lane_finalize test/repo 202 published 2>&1) || return 1
	[[ "$(bus_inbox_count ses_watchA1)" == 0 ]] || return 1
	# Each finalize runs in a command substitution, so the mocked remote stays active.
	on=$(release_lane_finalize test/repo 202 published 2>&1) || return 1
	[[ "$on" == "$off" ]] || return 1
	[[ "$(bus_inbox_count ses_watchA1)" == 1 && "$(bus_inbox_count ses_ownerA1)" == 1 ]] || return 1
	grep -q 'test/repo PR #202 published v1.2.4' "${AIDEVOPS_SESSION_BUS_DIR}"/inbox/ses_watchA1/*-msg_*.json || return 1
	jq -e '.type == "info" and .from.session_id == ""' "${AIDEVOPS_SESSION_BUS_DIR}"/inbox/ses_watchA1/*-msg_*.json >/dev/null || return 1
	# An idempotent retry of the same finalize (lane already terminal) sends nothing more.
	remote=$(jq -c '.active=false | .phase="terminal" | .tag="v1.2.4" | .terminal_receipt="published"' <<<"$acquired")
	release_lane_finalize test/repo 202 published >/dev/null 2>&1 || return 1
	[[ "$(bus_inbox_count ses_watchA1)" == 1 ]] || return 1
	return 0
)

for recovery_mode in unchanged moved owner source persistent forbidden quota server; do
	if run_finalize_ref_update_recovery_test "$recovery_mode"; then
		assert_result "finalize ref-update recovery: $recovery_mode" true
	else
		assert_result "finalize ref-update recovery: $recovery_mode" false
	fi
done
if run_finalize_idempotent_terminal_test; then assert_result 'finalize is idempotent when the remote lane is already terminal and still fails otherwise' true; else assert_result 'finalize is idempotent when the remote lane is already terminal and still fails otherwise' false; fi
if run_competing_source_test; then assert_result 'competing source receives active lane and reconcile action' true; else assert_result 'competing source receives active lane and reconcile action' false; fi
if run_same_source_adoption_test; then assert_result 'same source adopts durable lane without another bump' true; else assert_result 'same source adopts durable lane without another bump' false; fi
if run_terminal_lane_reacquire_test; then assert_result 'terminal lane can be atomically reserved by a later source' true; else assert_result 'terminal lane can be atomically reserved by a later source' false; fi
if run_setup_guard_test; then assert_result 'exact-tag deployment blocks generic setup and permits matching owner' true; else assert_result 'exact-tag deployment blocks generic setup and permits matching owner' false; fi
if run_setup_guard_contained_release_test; then assert_result 'generic setup continues only when its source contains the published lane tag' true; else assert_result 'generic setup continues only when its source contains the published lane tag' false; fi
if run_setup_guard_pulse_recovery_test; then assert_result 'exact-tag deployment permits only validated dedicated Pulse stale-runtime recovery' true; else assert_result 'exact-tag deployment permits only validated dedicated Pulse stale-runtime recovery' false; fi
if run_setup_guard_cache_fallback_test; then assert_result 'setup uses only valid cached lane state and keeps exact-tag fallback fail-closed' true; else assert_result 'setup uses only valid cached lane state and keeps exact-tag fallback fail-closed' false; fi
if run_merge_guard_test; then assert_result 'publisher lane never blocks ordinary merges' true; else assert_result 'publisher lane never blocks ordinary merges' false; fi
if run_merge_guard_api_uncertainty_test; then assert_result 'unavailable publisher lane does not freeze merges' true; else assert_result 'unavailable publisher lane does not freeze merges' false; fi
if run_local_admission_deferral_test; then assert_result 'local-admission read deferrals wait and retry without retrying mutations' true; else assert_result 'local-admission read deferrals wait and retry without retrying mutations' false; fi
if run_http_classification_test; then assert_result 'only verified HTTP 404 marks an absent lane; quota cooldowns return without waiting' true; else assert_result 'only verified HTTP 404 marks an absent lane; quota cooldowns return without waiting' false; fi
if run_reconcile_quota_test; then assert_result 'reconcile distinguishes quota and cooldown from genuine permission failures' true; else assert_result 'reconcile distinguishes quota and cooldown from genuine permission failures' false; fi
if run_legacy_and_api_failure_test; then assert_result 'legacy absent lane remains compatible while API uncertainty permits only generic setup' true; else assert_result 'legacy absent lane remains compatible while API uncertainty permits only generic setup' false; fi
if run_default_stale_boundary_and_fencing_test; then assert_result 'default stale recovery adopts at 299s, reclaims at 300s, and fences the prior owner' true; else assert_result 'default stale recovery adopts at 299s, reclaims at 300s, and fences the prior owner' false; fi
if run_stale_reclamation_guard_test; then assert_result 'preparing, tagged, and receipted lanes remain reconcile-only' true; else assert_result 'preparing, tagged, and receipted lanes remain reconcile-only' false; fi
if run_aggregate_recovery_rotation_test; then assert_result 'reviewed aggregate recovery rotates and can restore its lane transaction' true; else assert_result 'reviewed aggregate recovery rotates and can restore its lane transaction' false; fi
if run_aggregate_recovery_rejection_test; then assert_result 'aggregate recovery rejects competing owners and terminal lanes' true; else assert_result 'aggregate recovery rejects competing owners and terminal lanes' false; fi
if run_reserved_aggregate_authorization_test; then assert_result 'reserved aggregate authorization rotates through a resumable lane-first transaction' true; else assert_result 'reserved aggregate authorization rotates through a resumable lane-first transaction' false; fi
if run_failed_prepublication_reopen_test; then assert_result 'verified failed pre-publication lane recovery rotates ownership and rejects unsafe states' true; else assert_result 'verified failed pre-publication lane recovery rotates ownership and rejects unsafe states' false; fi
if run_failed_prepublication_resume_guard_test; then assert_result 'recovered pre-publication markers revalidate fenced refreshes and clear only at preparing' true; else assert_result 'recovered pre-publication markers revalidate fenced refreshes and clear only at preparing' false; fi
if run_failed_fenced_claim_reopen_test; then assert_result 'fenced publication claim that failed before tagging reopens with a null tag (GH#41636)' true; else assert_result 'fenced publication claim that failed before tagging reopens with a null tag (GH#41636)' false; fi
if run_lost_failure_transition_replay_test; then assert_result 'lost failure transition replays only with post-claim evidence and a dead executor (GH#41643)' true; else assert_result 'lost failure transition replays only with post-claim evidence and a dead executor (GH#41643)' false; fi
if run_aggregate_successor_transaction_test; then assert_result 'successor aggregation retries converge through one lane CAS transaction' true; else assert_result 'successor aggregation retries converge through one lane CAS transaction' false; fi
if run_dead_preparing_recovery_test; then assert_result 'dead tagless preparing recovery rotates ownership and preserves repeated recovery evidence' true; else assert_result 'dead tagless preparing recovery rotates ownership and preserves repeated recovery evidence' false; fi
if run_reclaimed_contract_recovery_test; then assert_result 'reclaimed fenced contract recovers through durable marker or verified immutable lineage' true; else assert_result 'reclaimed fenced contract recovers through durable marker or verified immutable lineage' false; fi
if run_reclaimed_contract_lineage_refusal_test; then assert_result 'missing or unknown reclaim lineage remains fail closed' true; else assert_result 'missing or unknown reclaim lineage remains fail closed' false; fi
if run_dead_preparing_refusal_test; then assert_result 'preparing recovery refuses live, foreign, unknown, published, mismatched, and raced lanes' true; else assert_result 'preparing recovery refuses live, foreign, unknown, published, mismatched, and raced lanes' false; fi
if run_owner_session_notice_test; then assert_result 'advisory owner session is recorded, hinted on refusal and notified once on finalize' true; else assert_result 'advisory owner session is recorded, hinted on refusal and notified once on finalize' false; fi

printf '\nTests run: %s, Failures: %s\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
