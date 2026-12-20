#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="$TEST_ROOT/home"
export AIDEVOPS_WORKTREE_BASE_DIR="$TEST_ROOT/worktrees"
mkdir -p "$HOME" "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42"
printf '1.2.4\n' >"$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42/VERSION"

# shellcheck source=../release-lane-helper.sh
source "$SCRIPT_DIR/release-lane-helper.sh"
# shellcheck source=../release-authorization-manifest-helper.sh
source "$SCRIPT_DIR/release-authorization-manifest-helper.sh"
# shellcheck source=../full-loop-release-aggregate-recovery.sh
source "$SCRIPT_DIR/full-loop-release-aggregate-recovery.sh"

REPO_ROOT="$TEST_ROOT/repo"
mkdir -p "$REPO_ROOT"
SNAPSHOT=2222222222222222222222222222222222222222
EXPECTED='101@1111111111111111111111111111111111111111'
BASE_STATE='{"schema_version":1,"repository":"test/repo","active":true,"source_pr":101,"expected_sources":"101@1111111111111111111111111111111111111111","phase":"preparing","tag":null,"owner":"process-42","operation_token":"token-old","updated_at":"2020-01-01T00:00:00Z","terminal_receipt":null,"reservation_contract":"fenced-prepublication/v1","executor":{"host_id":"local","pid":42,"started_at":"old"},"snapshot_sha":"2222222222222222222222222222222222222222","snapshot_base":"1111111111111111111111111111111111111111","snapshot_base_tag":"v1.2.3","snapshot_base_object":"3333333333333333333333333333333333333333","snapshot_manifest_bound":true}'
STATE="$BASE_STATE"
AUTHORIZATION="$EXPECTED"
CHANNELS_ABSENT=true
SURVIVING_PROCESS=false
PROTECTED_BRANCH=false
PERMISSION=true
LANE_ABSENT=false
RECOVERY_CALLS=0
CAPTURED_EVIDENCE=""

release_lane_read() {
	[[ "$LANE_ABSENT" == "false" ]] || return 2
	_AIDEVOPS_RELEASE_LANE_JSON="$STATE"
	_AIDEVOPS_RELEASE_LANE_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
	return 0
}

_full_loop_read_release_authorization() {
	printf '%s\n' "$AUTHORIZATION"
	return 0
}

_full_loop_release_expected_tag_at_commit() {
	[[ "$1" == "$SNAPSHOT" && "$2" == "patch" ]] || return 1
	printf 'v1.2.4\n'
	return 0
}

_full_loop_recovery_verify_channels_absent() {
	[[ "$1" == "test/repo" && "$2" == "v1.2.4" && "$CHANNELS_ABSENT" == "true" ]]
	return $?
}

_full_loop_recovery_process_uses_path() {
	[[ "$SURVIVING_PROCESS" == "false" ]]
	return $?
}

_release_lane_executor_observe() {
	printf '{"state":"%s"}\n' "$EXECUTOR_STATE"
	return 0
}

git() {
	local args="$*"
	case "$args" in
	*"rev-parse HEAD"*) printf '%s\n' "$SNAPSHOT" ;;
	*"symbolic-ref -q HEAD"*) return 1 ;;
	*"show-ref --verify --quiet refs/tags/v1.2.4"*)
		[[ "$LOCAL_TAG" == "false" ]] && return 1
		return 0
		;;
	*"worktree list --porcelain"*)
		[[ "$REGISTRY_ERROR" == "false" ]] || return 128
		[[ "$REGISTERED" == "true" ]] && printf 'worktree %s\n' "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42"
		return 0
		;;
	*"worktree add --detach"*)
		[[ "$6" == "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42" && "$7" == "$SNAPSHOT" ]] || return 1
		mkdir -p "$6"
		printf '1.2.3\n' >"$6/VERSION"
		RECONSTRUCT_CALLS=$((RECONSTRUCT_CALLS + 1))
		;;
	*"ls-remote --heads origin refs/heads/chore/release-v1.2.4-provenance"*)
		[[ "$PROTECTED_BRANCH" == "false" ]] && return 0
		printf '%s\t%s\n' 4444444444444444444444444444444444444444 refs/heads/chore/release-v1.2.4-provenance
		;;
	*) return 1 ;;
	esac
	return 0
}

 # Recovery-state unit fixtures use the existing fake Git boundary below.
 # Native creator registration and retained failures have separate coverage.
worktree_create_registered() {
	local repo="$1" path="$2" ref="$3"
	shift 3
	[[ "${AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH:-}" == "$path" ]] || return 1
	git -C "$repo" worktree add "$@" "$path" "$ref"
	return $?
}

release_lane_recover_dead_preparing() {
	[[ "$1" == "test/repo" && "$2" == "101" && "$3" == "$EXPECTED" && "$4" == "v1.2.4" ]] || return 1
	RECOVERY_CALLS=$((RECOVERY_CALLS + 1))
	CAPTURED_EVIDENCE="$5"
	return 0
}

gh() {
	[[ "$*" == 'api repos/test/repo --jq '* ]] || return 1
	printf '%s\n' "$PERMISSION"
	return 0
}

reset_fixture() {
	STATE="$BASE_STATE"
	AUTHORIZATION="$EXPECTED"
	CHANNELS_ABSENT=true
	SURVIVING_PROCESS=false
	PROTECTED_BRANCH=false
	PERMISSION=true
	LANE_ABSENT=false
	RECOVERY_CALLS=0
	CAPTURED_EVIDENCE=""
	EXECUTOR_STATE=dead
	LOCAL_TAG=false
	REGISTERED=false
	REGISTRY_ERROR=false
	RECONSTRUCT_CALLS=0
	mkdir -p "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42"
	printf '1.2.4\n' >"$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42/VERSION"
	return 0
}

reset_fixture
_full_loop_recovery_dead_preparing test/repo 101 "$EXPECTED" patch >/dev/null
[[ "$RECOVERY_CALLS" -eq 1 ]] || exit 1
jq -e '.attempted_tag == "v1.2.4" and .worktree_state == "isolated"
	and .remote_tag == "absent" and .github_release == "absent"
	and .npm == "absent" and .homebrew == "absent" and .protected_branch == "absent"' \
	<<<"$CAPTURED_EVIDENCE" >/dev/null
printf 'PASS dead preparing recovery proves isolated worktree and absent channels before one CAS\n'

reset_fixture
normalized_retry=$(_full_loop_recovery_resolve_lane_authorization 101 "$EXPECTED")
_full_loop_recovery_dead_preparing test/repo 101 "$normalized_retry" patch >/dev/null
[[ "$normalized_retry" == "$EXPECTED" && "$RECOVERY_CALLS" -eq 1 ]] || exit 1
printf 'PASS repeated PR-only assertion reaches fenced dead preparing recovery\n'

reset_fixture
if normalized_retry=$(_full_loop_recovery_resolve_lane_authorization 102 "$EXPECTED"); then
	printf 'FAIL changed PR set normalized against the immutable manifest\n' >&2
	exit 1
fi
[[ "$RECOVERY_CALLS" -eq 0 && "$RECONSTRUCT_CALLS" -eq 0 ]] || exit 1
printf 'PASS changed PR set fails before recovery or publication-side mutation\n'

reset_fixture
LANE_ABSENT=true
absent_rc=0
_full_loop_recovery_dead_preparing test/repo 101 "$EXPECTED" patch >/dev/null 2>&1 || absent_rc=$?
[[ "$absent_rc" -eq 2 && "$RECOVERY_CALLS" -eq 0 ]] || exit 1
printf 'PASS absent lane falls through to the ordinary release path\n'

for refusal in authorization channels process permission branch version; do
	reset_fixture
	case "$refusal" in
	authorization) AUTHORIZATION='101@9999999999999999999999999999999999999999' ;;
	channels) CHANNELS_ABSENT=false ;;
	process) SURVIVING_PROCESS=true ;;
	permission) PERMISSION=false ;;
	branch) PROTECTED_BRANCH=true ;;
	version) printf '1.2.5\n' >"$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42/VERSION" ;;
	esac
	if _full_loop_recovery_dead_preparing test/repo 101 "$EXPECTED" patch >/dev/null 2>&1; then
		printf 'FAIL unsafe %s state was recovered\n' "$refusal" >&2
		exit 1
	fi
	[[ "$RECOVERY_CALLS" -eq 0 ]] || exit 1
done
printf 'PASS preparing recovery refuses authorization, channel, process, branch, and worktree uncertainty\n'

reset_fixture
rm -rf "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42"
_full_loop_recovery_dead_preparing test/repo 101 "$EXPECTED" patch >/dev/null
[[ "$RECOVERY_CALLS" -eq 1 && "$RECONSTRUCT_CALLS" -eq 1 ]] || exit 1
jq -e '.worktree_reconstructed == true and .worktree_head == "2222222222222222222222222222222222222222"' <<<"$CAPTURED_EVIDENCE" >/dev/null
printf 'PASS missing preparation reconstructed from exact snapshot with explicit evidence\n'

(
	unset -f git
	REPO_ROOT="$TEST_ROOT/real-repo"
	AIDEVOPS_WORKTREE_BASE_DIR="$TEST_ROOT/real-worktrees"
	mkdir -p "$REPO_ROOT" "$AIDEVOPS_WORKTREE_BASE_DIR"
	git init -q "$REPO_ROOT"
	printf '1.2.3\n' >"$REPO_ROOT/VERSION"
	git -C "$REPO_ROOT" add VERSION
	git -C "$REPO_ROOT" -c user.name=Fixture -c user.email=fixture@example.invalid \
		-c commit.gpgsign=false commit -qm snapshot
	SNAPSHOT=$(git -C "$REPO_ROOT" rev-parse HEAD)
	_full_loop_recovery_restore_preparation 101 42 \
		"$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42" "$SNAPSHOT" v1.2.4
	[[ "$(git -C "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42" rev-parse HEAD)" == "$SNAPSHOT" ]]
	if git -C "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42" symbolic-ref -q HEAD; then
		exit 1
	fi
	[[ "$_FULL_LOOP_RECOVERY_WORKTREE_RECONSTRUCTED" == "true" ]]
)
printf 'PASS real Git reconstruction creates a detached exact-snapshot worktree\n'

for refusal in authorization channels process permission branch executor registration local_tag registry_error directory_symlink symlink; do
	reset_fixture
	rm -rf "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42"
	case "$refusal" in
	authorization) AUTHORIZATION='101@9999999999999999999999999999999999999999' ;;
	channels) CHANNELS_ABSENT=false ;;
	process) SURVIVING_PROCESS=true ;;
	permission) PERMISSION=false ;;
	branch) PROTECTED_BRANCH=true ;;
	executor) EXECUTOR_STATE=unknown ;;
	registration) REGISTERED=true ;;
	local_tag) LOCAL_TAG=true ;;
	registry_error) REGISTRY_ERROR=true ;;
	directory_symlink)
		mkdir -p "$TEST_ROOT/symlink-target"
		printf '1.2.3\n' >"$TEST_ROOT/symlink-target/VERSION"
		ln -s "$TEST_ROOT/symlink-target" "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42"
		;;
	symlink) ln -s "$TEST_ROOT/missing" "$AIDEVOPS_WORKTREE_BASE_DIR/aidevops-release-101-42" ;;
	esac
	if _full_loop_recovery_dead_preparing test/repo 101 "$EXPECTED" patch >/dev/null 2>&1; then
		printf 'FAIL unsafe missing-worktree %s state was recovered\n' "$refusal" >&2
		exit 1
	fi
	[[ "$RECOVERY_CALLS" -eq 0 && "$RECONSTRUCT_CALLS" -eq 0 ]] || exit 1
done
printf 'PASS missing preparation refuses uncertain ownership, publication, registration, and paths\n'

(
	# shellcheck source=../full-loop-release-reconcile.sh
	source "$SCRIPT_DIR/full-loop-release-reconcile.sh"
	# shellcheck source=../release-authorization-manifest-helper.sh
	source "$SCRIPT_DIR/release-authorization-manifest-helper.sh"
	_full_loop_release_source_json_from_tag() {
		printf '{"source_pr":101,"source_merge":"1111111111111111111111111111111111111111","aggregated_sources":[]}\n'
		return 0
	}
	_version_manager_local_tag_identity() {
		[[ "$1" == "v1.2.4" ]] || return 1
		_VERSION_MANAGER_LOCAL_TAG_OBJECT=4444444444444444444444444444444444444444
		_VERSION_MANAGER_LOCAL_TAG_COMMIT=5555555555555555555555555555555555555555
		return 0
	}
	git() {
		[[ "$*" == *'rev-parse 5555555555555555555555555555555555555555^' ]] || return 1
		printf '%s\n' "$SNAPSHOT"
		return 0
	}
	_full_loop_release_verify_protected_source_provenance() {
		_FULL_LOOP_RELEASE_PATH="${TEST_ROOT}/tag-checkout"
		[[ "$VALID_SOURCE" == "true" ]]
		return $?
	}
	_release_lane_executor_capture() {
		printf '{"host_id":"local","pid":43,"started_at":"new"}\n'
		return 0
	}
	# GH#34433: same-source reclaim drops the contract and records its predecessor.
	RECLAIM_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
	RECLAIMED_JQ='del(.reservation_contract) | .phase="reconcile-required"
		| .reservation_contract_reclaim={type:"same-source-reclaim/v1",
			prior_contract:"fenced-prepublication/v1",
			previous_head:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",reclaimed_at:"2020-01-01T00:00:00Z"}'
	_release_lane_state_at_head() {
		[[ "$1" == "test/repo" && "$2" == "$RECLAIM_HEAD" ]] || return 1
		printf '%s\n' "$PREDECESSOR_STATE"
		return 0
	}
	_release_lane_write() {
		[[ "$1" == "test/repo" && "$3" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ]] || return 1
		[[ "$CAS_FAIL" == "false" ]] || return 75
		STATE="$2"
		RECOVERY_CALLS=$((RECOVERY_CALLS + 1))
		return 0
	}
	_version_manager_queue_protected_main_release() {
		[[ "$1" == "1.2.4" && "$REPO_ROOT" == "${TEST_ROOT}/tag-checkout" ]] || return 1
		[[ "$AIDEVOPS_VERSION_MANAGER_REPO_SLUG" == "test/repo" ]] || return 1
		if [[ "$FENCE_RACE" == "true" ]]; then
			STATE=$(jq '.operation_token = "competing-fixture"' <<<"$STATE") || return 1
		fi
		_version_manager_require_aggregate_fence || return 1
		printf 'queued\n' >>"${TEST_ROOT}/preserved-queue.log"
		return 0
	}
	reset_preserved_fixture() {
		# Do not follow the dangling path deliberately left by the preceding fixture.
		STATE="$BASE_STATE"
		AUTHORIZATION="$EXPECTED"
		CHANNELS_ABSENT=true
		SURVIVING_PROCESS=false
		PERMISSION=true
		LANE_ABSENT=false
		EXECUTOR_STATE=dead
		RECOVERY_CALLS=0
		VALID_SOURCE=true
		CAS_FAIL=false
		FENCE_RACE=false
		PREDECESSOR_STATE=$(jq -c '.phase="reserved"' <<<"$BASE_STATE")
		rm -f "${TEST_ROOT}/preserved-queue.log"
		return 0
	}
	reset_preserved_fixture
	queue_rc=0
	_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null || queue_rc=$?
	[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 1 && -e "${TEST_ROOT}/preserved-queue.log" ]]
	jq -e '.phase == "remote-publication" and .tag == "v1.2.4"
		and .operation_token != "token-old"
		and .preserved_tag_recovery.tag_object == "4444444444444444444444444444444444444444"
		and .preserved_tag_recovery.release_commit == "5555555555555555555555555555555555555555"
		and .expected_sources == "101@1111111111111111111111111111111111111111"' <<<"$STATE" >/dev/null
	# An interruption after the claim but before PR creation retains the same tag.
	queue_rc=0
	_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null || queue_rc=$?
	[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 2 ]]
	printf 'PASS preserved signed candidate resumes after either preparation interruption without a bump\n'
	# GH#42742: exercise the not-requested receipt route through the real claim,
	# CAS and publication fence. The protected head must survive every re-read.
	(
		interrupted_sha=6666666666666666666666666666666666666666
		original_object=4444444444444444444444444444444444444444
		original_commit=5555555555555555555555555555555555555555
		fixture_base_object=3333333333333333333333333333333333333333
		base_commit=1111111111111111111111111111111111111111
		_VERSION_MANAGER_PROTECTED_RELEASE_HEAD="$interrupted_sha"
		_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH=chore/release-v1.2.4-provenance
		_full_loop_release_source_json_from_tag() {
			jq -cn --arg sha "$SNAPSHOT" --arg base "$base_commit" \
				'{mode:"snapshot",snapshot_base:$base,source_pr:101,source_merge:$sha,aggregated_sources:[{pr:101,merge:$sha}]}'
			return 0
		}
		git() {
			case "$*" in
			*"rev-parse $original_commit^") printf '%s\n' "$SNAPSHOT" ;;
			*"rev-parse --verify refs/tags/v1.2.3") printf '%s\n' "$fixture_base_object" ;;
			*"rev-parse --verify refs/tags/v1.2.4") printf '%s\n' "$original_object" ;;
			*"rev-parse $fixture_base_object^{commit}") printf '%s\n' "$base_commit" ;;
			*"verify-tag $original_object") [[ "$scenario" != unsigned ]] || return 1 ;;
			*"cat-file tag $original_object") printf 'object %s\ntype commit\ntag v1.2.4\n' "$original_commit" ;;
			*"ls-remote origin refs/aidevops/release-tags/v1.2.4")
				[[ "$scenario" != no_stage ]] || return 0
				printf '%s\trefs/aidevops/release-tags/v1.2.4\n' "$envelope"
				;;
			*"rev-parse refs/remotes/origin/chore/release-v1.2.4-provenance") printf '%s\n' "$original_commit" ;;
			*) return 1 ;;
			esac
			return 0
		}
		# GH#43378: exercise the real head resolution, failure parser, CAS and
		# before-queue fence. A staged ref by itself never authorizes a retry.
		(
			envelope=7777777777777777777777777777777777777777
			_VERSION_MANAGER_PROTECTED_RELEASE_HEAD="$original_commit"
			_full_loop_release_latest_tag() {
				printf 'v1.2.4\n'
				return 0
			}
			_full_loop_release_evidence_path() {
				printf '%s/failure.json\n' "$TEST_ROOT"
				return 0
			}
			_version_manager_build_staged_tag_envelope() {
				[[ "$1" == "$original_object" && "$2" == "$original_commit" ]] || return 1
				_VERSION_MANAGER_STAGED_TAG_ENVELOPE="$envelope"
				[[ "$scenario" != wrong_stage ]] || _VERSION_MANAGER_STAGED_TAG_ENVELOPE="$SNAPSHOT"
				return 0
			}
			_version_manager_remote_branch_head() {
				_VERSION_MANAGER_PROTECTED_RELEASE_HEAD="$original_commit"
				[[ "$scenario" != wrong_head ]] || _VERSION_MANAGER_PROTECTED_RELEASE_HEAD="$SNAPSHOT"
				return 0
			}
			_version_manager_fetch_recovery_branch() {
				[[ "$1" == "$_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH" ]] || return 1
				return 0
			}
			gh() {
				case "$*" in
				"api repos/test/repo --jq "*) printf 'true\n' ;;
				*"repos/test/repo/pulls"*) [[ "$scenario" == existing_pr ]] && printf 'false\n' || printf 'true\n' ;;
				*) return 1 ;;
				esac
				return 0
			}
			for scenario in staged wrong_stage no_stage wrong_head existing_pr wrong_attempt missing_record unsigned live; do
				reset_preserved_fixture
				AUTHORIZATION="101@$SNAPSHOT"
				STATE=$(jq --arg expected "$AUTHORIZATION" '.expected_sources=$expected
					| .phase="reconcile-required" | .tag="v1.2.4" | .intended_tag=.tag
					| .preparing_contract="fenced-preparing/v1"' <<<"$STATE")
				jq -n --arg sha "$SNAPSHOT" --arg scenario "$scenario" \
					'{schema_version:1,status:"failed",repository:"test/repo",requested_pr:101,
					requested_merge:$sha,release_source_pr:101,current_head:$sha,recorded_at:"2026-12-20",
					attempted_tag:(if $scenario=="wrong_attempt" then "v1.2.5" else "v1.2.4" end),
					release_type:"patch"}' >"$TEST_ROOT/failure.json"
				[[ "$scenario" != missing_record ]] || rm -f "$TEST_ROOT/failure.json"
				[[ "$scenario" != live ]] || EXECUTOR_STATE=alive
				queue_rc=0
				_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null 2>&1 || queue_rc=$?
				if [[ "$scenario" == staged ]]; then
					[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 1 && -e "$TEST_ROOT/preserved-queue.log" ]]
					jq -e --arg head "$original_commit" '.preserved_tag_recovery.protected_head == $head' <<<"$STATE" >/dev/null
				else
					[[ "$queue_rc" -ne 8 && "$queue_rc" -ne 0 && "$RECOVERY_CALLS" -eq 0 && ! -e "$TEST_ROOT/preserved-queue.log" ]]
				fi
			done
		)
		printf 'PASS failed staged handoff requires exact failed attempt, envelope and direct branch without a PR\n'
		_full_loop_release_interrupted_head() {
			[[ "${*:1:4}" == "test/repo v1.2.4 $SNAPSHOT $_VERSION_MANAGER_LOCAL_TAG_COMMIT" ]] || return 1
			[[ "$scenario" != missing ]] || return 1
			if [[ "$scenario" == unpushed ]]; then
				printf '\n'
				return 0
			fi
			printf '%s\n' "$interrupted_sha"
			return 0
		}
		_version_manager_remote_branch_head() {
			[[ "$1" == "$_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH" ]] || return 1
			if [[ "$scenario" == drift ]]; then
				_VERSION_MANAGER_PROTECTED_RELEASE_HEAD="$SNAPSHOT"
			fi
			return 0
		}
		for scenario in valid unpushed missing drift live unknown process channels authorization stale tag contract status unsigned base; do
			reset_preserved_fixture
			AUTHORIZATION="101@$SNAPSHOT"
			STATE=$(jq --arg expected "$AUTHORIZATION" '.expected_sources=$expected
				| .phase="publication-committing" | .tag="v1.2.4" | .intended_tag=.tag
				| .preparing_contract="fenced-preparing/v1"' <<<"$STATE")
			mode=reconcile
			case "$scenario" in
			live) EXECUTOR_STATE=alive ;;
			unknown) EXECUTOR_STATE=unknown ;;
			process) SURVIVING_PROCESS=true ;;
			channels) CHANNELS_ABSENT=false ;;
			authorization) AUTHORIZATION='' ;;
			stale) CAS_FAIL=true ;;
			tag) STATE=$(jq '.intended_tag="v1.2.5"' <<<"$STATE") ;;
			base) STATE=$(jq '.snapshot_base=.snapshot_sha' <<<"$STATE") ;;
			contract) STATE=$(jq 'del(.preparing_contract)' <<<"$STATE") ;;
			status) mode=status ;;
			esac
			queue_rc=0
			_full_loop_release_recover_existing_protected_pr_lane test/repo 101 v1.2.4 "$mode" \
				>/dev/null 2>&1 || queue_rc=$?
			case "$scenario" in
			valid)
				[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 1 && -e "${TEST_ROOT}/preserved-queue.log" ]]
				jq -e --arg head "$interrupted_sha" '.phase == "remote-publication"
					and .preserved_tag_recovery.protected_head == $head' <<<"$STATE" >/dev/null
				;;
			unpushed)
				# GH#42808: nothing pushed, so the claim pins no head and queues normally.
				[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 1 && -e "${TEST_ROOT}/preserved-queue.log" ]]
				jq -e '.phase == "remote-publication"
					and (.preserved_tag_recovery | has("protected_head") | not)' <<<"$STATE" >/dev/null
				;;
			drift) [[ "$queue_rc" -eq 1 && "$RECOVERY_CALLS" -eq 1 && ! -e "${TEST_ROOT}/preserved-queue.log" ]] ;;
			status) [[ "$queue_rc" -eq 0 && "$RECOVERY_CALLS" -eq 0 ]] ;;
			*) [[ "$queue_rc" -ne 8 && "$queue_rc" -ne 0 && "$RECOVERY_CALLS" -eq 0 ]] ;;
			esac
		done
	)
	printf 'PASS interrupted signed branch requires a fenced claim and the same head at publication\n'
	# GH#34433: a version-manager failure after local signing leaves the lane in
	# reconcile-required with no tag; the same proofs make it claimable.
	reset_preserved_fixture
	STATE=$(jq '.phase="reconcile-required"' <<<"$STATE")
	queue_rc=0
	_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null || queue_rc=$?
	[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 1 && -e "${TEST_ROOT}/preserved-queue.log" ]]
	jq -e '.phase == "remote-publication" and .tag == "v1.2.4"
		and .preserved_tag_recovery.tag_object == "4444444444444444444444444444444444444444"' <<<"$STATE" >/dev/null
	printf 'PASS reconcile-required lane with a preserved signed tag is claimed without a bump\n'
	reset_preserved_fixture
	STATE=$(jq '.phase="reconcile-required"' <<<"$STATE")
	EXECUTOR_STATE=alive
	deferred_output=$(_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 2>&1 >/dev/null) || true
	[[ "$deferred_output" == *'not claimed: previous release executor is alive'* &&
		"$deferred_output" == *'aidevops release status 101'* && "$RECOVERY_CALLS" -eq 0 ]]
	printf 'PASS deferred preserved-tag claim prints its reason and next command\n'
	reset_preserved_fixture
	STATE=$(jq -c "$RECLAIMED_JQ" <<<"$STATE")
	queue_rc=0
	_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null || queue_rc=$?
	[[ "$queue_rc" -eq 8 && "$RECOVERY_CALLS" -eq 1 && -e "${TEST_ROOT}/preserved-queue.log" ]]
	jq -e --arg head "$RECLAIM_HEAD" '.phase == "remote-publication" and .reservation_contract == null
		and .preserved_tag_recovery.reservation_lineage.previous_head == $head' <<<"$STATE" >/dev/null
	printf 'PASS reclaimed lane with verified fenced lineage is claimed and records that lineage\n'
	for refusal in provenance authorization manifest channels process permission alive unknown competing phase snapshot contract cas reconcile_tagged reconcile_alive reclaim_unfenced reclaim_diverged; do
		reset_preserved_fixture
		case "$refusal" in
		provenance) VALID_SOURCE=false ;;
		authorization) AUTHORIZATION='101@9999999999999999999999999999999999999999' ;;
		manifest)
			STATE=$(jq '.expected_sources="101@9999999999999999999999999999999999999999"' <<<"$STATE")
			AUTHORIZATION='101@9999999999999999999999999999999999999999'
			;;
		channels) CHANNELS_ABSENT=false ;;
		process) SURVIVING_PROCESS=true ;;
		permission) PERMISSION=false ;;
		alive | unknown) EXECUTOR_STATE="$refusal" ;;
		competing) STATE=$(jq '.source_pr=102' <<<"$STATE") ;;
		phase) STATE=$(jq '.phase="reserved"' <<<"$STATE") ;;
		snapshot) STATE=$(jq '.snapshot_sha="9999999999999999999999999999999999999999"' <<<"$STATE") ;;
		contract) STATE=$(jq 'del(.reservation_contract)' <<<"$STATE") ;;
		cas) CAS_FAIL=true ;;
		reconcile_tagged) STATE=$(jq '.phase="reconcile-required" | .tag="v1.2.4"' <<<"$STATE") ;;
		reconcile_alive)
			STATE=$(jq '.phase="reconcile-required"' <<<"$STATE")
			EXECUTOR_STATE=alive
			;;
		reclaim_unfenced)
			STATE=$(jq -c "$RECLAIMED_JQ" <<<"$STATE")
			PREDECESSOR_STATE=$(jq -c 'del(.reservation_contract)' <<<"$PREDECESSOR_STATE")
			;;
		reclaim_diverged)
			STATE=$(jq -c "$RECLAIMED_JQ" <<<"$STATE")
			PREDECESSOR_STATE=$(jq -c '.snapshot_sha="9999999999999999999999999999999999999999"' <<<"$PREDECESSOR_STATE")
			;;
		esac
		queue_rc=0
		_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null 2>&1 || queue_rc=$?
		[[ "$queue_rc" -ne 8 && "$queue_rc" -ne 0 && "$RECOVERY_CALLS" -eq 0 && ! -e "${TEST_ROOT}/preserved-queue.log" ]] || {
			printf 'FAIL unsafe preserved-tag %s state queued publication\n' "$refusal" >&2
			exit 1
		}
	done
	reset_preserved_fixture
	FENCE_RACE=true
	queue_rc=0
	_full_loop_release_queue_preserved_tag test/repo 101 v1.2.4 >/dev/null 2>&1 || queue_rc=$?
	[[ "$queue_rc" -eq 1 && "$RECOVERY_CALLS" -eq 1 && ! -e "${TEST_ROOT}/preserved-queue.log" ]]
	printf 'PASS preserved-tag recovery fails closed before CAS and at the publication fence\n'
	# GH#42808: the real resolver reports "nothing pushed" only on proven absence.
	(
		_full_loop_release_latest_tag() {
			printf 'v1.2.4\n'
			return 0
		}
		git() {
			[[ "$*" == *"ls-remote origin refs/aidevops/release-tags/v1.2.4" ]] || return 1
			[[ "$STAGING_RC" -eq 0 ]] || return "$STAGING_RC"
			printf '%s' "$STAGING"
			return 0
		}
		gh() {
			[[ "$PR_RC" -eq 0 ]] || return "$PR_RC"
			printf '%s\n' "$PR_EMPTY"
			return 0
		}
		_version_manager_remote_branch_head() {
			_VERSION_MANAGER_PROTECTED_RELEASE_HEAD=""
			return "$BRANCH_RC"
		}
		resolve() {
			local head="" rc=0
			head=$(_full_loop_release_interrupted_head test/repo v1.2.4 "$SNAPSHOT" \
				5555555555555555555555555555555555555555 "${1:-}") || rc=$?
			printf '%s:%s\n' "$rc" "$head"
			return 0
		}
		STAGING='' PR_EMPTY=true BRANCH_RC=0 STAGING_RC=0 PR_RC=0
		[[ "$(resolve)" == "0:" ]]
		# Lookup failures are never read as absence.
		STAGING_RC=128
		[[ "$(resolve)" == 1:* ]]
		STAGING_RC=0 PR_RC=1
		[[ "$(resolve)" == 1:* ]]
		PR_RC=0
		[[ "$(resolve 6666666666666666666666666666666666666666)" == 1:* ]]
		STAGING=$'7777777777777777777777777777777777777777\trefs/aidevops/release-tags/v1.2.4'
		[[ "$(resolve)" == 1:* ]]
		STAGING='' PR_EMPTY=false
		[[ "$(resolve)" == 1:* ]]
		PR_EMPTY=true BRANCH_RC=1
		[[ "$(resolve)" == 1:* ]]
	)
	printf 'PASS unpushed signed tag resolves to no head only when staging, PR and branch are proven absent\n'
)
