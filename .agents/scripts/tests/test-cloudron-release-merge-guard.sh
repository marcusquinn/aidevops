#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#37955: every merge transport must require release authority for an
# unlabelled Cloudron manifest version bump.
set -euo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="${TEST_DIR}/.."
# shellcheck source=../cloudron-release-approval-helper.sh
source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
# shellcheck source=../cloudron-release-merge-guard-lib.sh
source "${SOURCE_DIR}/cloudron-release-merge-guard-lib.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
CALLS="${TEST_ROOT}/calls"
SCENARIO=""
AUTHORIZED=false

gh() {
	printf '%s\n' "$*" >>"$CALLS"
	case "$*" in
	'api repos/owner/app/pulls/7')
		local head="$HEAD_SHA"
		[[ "$SCENARIO" != head_moved ]] || head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
		jq -cn --arg head "$head" --arg scenario "$SCENARIO" '{head:{sha:$head},base:{ref:"main"},auto_merge:null}
			| if $scenario == "stacked" then .base.ref = "feature/x"
			  elif $scenario == "auto" or $scenario == "files_error_auto" then .auto_merge = {merge_method:"squash"}
			  elif $scenario == "review_hold" then .labels = [{name:"hold-for-review"}]
			  else . end'
		;;
	'pr merge 7 --repo owner/app --disable-auto') ;;
	'api repos/owner/app/pulls/7/files?per_page=100 --paginate')
		[[ "$SCENARIO" != files_error && "$SCENARIO" != files_error_auto ]] || return 1
		if [[ "$SCENARIO" == no_manifest ]]; then
			printf '[{"filename":"README.md"}]\n'
		else
			printf '[{"filename":"Dockerfile"}][{"filename":"CloudronManifest.json"}]\n'
		fi
		;;
	"api repos/owner/app/contents/CloudronManifest.json?ref=${HEAD_SHA} --jq .content | @base64d")
		if [[ "$SCENARIO" == same_version ]]; then
			printf '{"version":"1.2.2","memoryLimit":1}\n'
		else
			printf '{"version":"1.2.3"}\n'
		fi
		;;
	'api repos/owner/app/contents/CloudronManifest.json?ref=main --jq .content | @base64d')
		printf '{"version":"1.2.2"}\n'
		;;
	*)
		printf 'Unexpected gh call: %s\n' "$*" >&2
		return 9
		;;
	esac
	return 0
}

release_authorize() {
	printf 'authorize %s\n' "$*" >>"$CALLS"
	[[ "$AUTHORIZED" == true ]] || return 1
	return 0
}

release_ensure_labels() {
	printf 'ensure-labels %s\n' "$*" >>"$CALLS"
	return 0
}

gh_pr_edit_safe() {
	printf 'pr-edit %s\n' "$*" >>"$CALLS"
	return 0
}

run_guard() {
	local scenario="$1" authorized="$2" expected_rc="$3" expect_hold="$4" dry_run="${5:-0}"
	local rc=0 held=false calls=""
	SCENARIO="$scenario"
	AUTHORIZED="$authorized"
	: >"$CALLS"
	DRY_RUN="$dry_run" release_merge_guard owner/app 7 "$HEAD_SHA" 2>/dev/null || rc=$?
	calls=$(<"$CALLS")
	[[ "$calls" != *'pr-edit 7 --repo owner/app --add-label release-approval-required --add-label hold-for-review'* ]] || held=true
	if [[ "$rc" -ne "$expected_rc" || "$held" != "$expect_hold" ]]; then
		printf 'FAIL %s authorized=%s rc=%s held=%s\n' "$scenario" "$authorized" "$rc" "$held"
		return 1
	fi
	printf 'PASS %s authorized=%s dry_run=%s\n' "$scenario" "$authorized" "$dry_run"
	return 0
}

run_guard no_manifest false 0 false
if grep -q '^authorize' "$CALLS"; then exit 1; fi
run_guard same_version false 0 false
run_guard bump true 0 false
run_guard bump false 1 true
run_guard bump false 1 false 1
run_guard head_moved true 1 false
run_guard files_error true 1 false
if grep -q '^authorize' "$CALLS"; then exit 1; fi
printf 'PASS indeterminate evidence never reaches authorization\n'
# A stacked base cannot publish; its later PR into main is gated instead.
run_guard stacked false 0 false
if grep -q 'files' "$CALLS"; then exit 1; fi
run_guard auto false 1 true
grep -q -- '--disable-auto' "$CALLS" || exit 1
run_guard bump false 1 true
if grep -q -- '--disable-auto' "$CALLS"; then exit 1; fi
printf 'PASS held bump cancels pending native auto-merge only\n'
run_guard files_error_auto true 1 false
grep -q -- '--disable-auto' "$CALLS" || exit 1
printf 'PASS unknown evidence still cancels pending native auto-merge\n'
# An independent review hold must not be adopted (and later cleared) by
# release processing, so the guard blocks without adding release labels.
run_guard review_hold false 1 false
if grep -q 'pr-edit' "$CALLS"; then exit 1; fi
printf 'PASS independent hold-for-review is preserved\n'
: >"$CALLS"
if CLOUDRON_RELEASE_GUARD_READ_ONLY=1 release_merge_guard owner/app 7 "$HEAD_SHA" 2>/dev/null; then exit 1; fi
if grep -q 'pr-edit' "$CALLS"; then exit 1; fi
printf 'PASS diagnostic read-only mode blocks without writing holds\n'

# Library routing: unregistered repos make no helper/API calls; an unreadable
# registry fails closed.
printf '%s\n' '{"initialized_repos":[{"slug":"owner/other","app_type":"cloudron-package"}]}' >"${TEST_ROOT}/repos.json"
AIDEVOPS_REPOS_FILE="${TEST_ROOT}/repos.json" cloudron_release_merge_guard owner/app 7 "$HEAD_SHA" ',bug,'
printf '%s\n' '{"initialized_repos":[{"slug":"owner/app","app_type":"cloudron-package","maintenance":false}]}' >"${TEST_ROOT}/repos.json"
AIDEVOPS_REPOS_FILE="${TEST_ROOT}/repos.json" cloudron_release_merge_guard owner/app 7 "$HEAD_SHA" ''
AIDEVOPS_REPOS_FILE="${TEST_ROOT}/missing.json" cloudron_release_merge_guard owner/app 7 "$HEAD_SHA" ''
printf 'PASS unregistered or unmaintained repos skip the gate\n'
printf 'not json\n' >"${TEST_ROOT}/repos.json"
if AIDEVOPS_REPOS_FILE="${TEST_ROOT}/repos.json" cloudron_release_merge_guard owner/app 7 "$HEAD_SHA" '' 2>/dev/null; then
	printf 'FAIL unreadable registry allowed merge\n'
	exit 1
fi
printf 'PASS unreadable registry fails closed\n'

# A labelled release whose authorization fails also cancels native auto-merge.
mkdir -p "${TEST_ROOT}/fake"
cat >"${TEST_ROOT}/fake/cloudron-release-approval-helper.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_CALLS}"
[[ "$1" == authorize && "${FAKE_AUTHORIZED:-false}" == true ]] && exit 0
[[ "$1" == cancel-auto-merge ]] && exit 0
exit 1
FAKE
chmod +x "${TEST_ROOT}/fake/cloudron-release-approval-helper.sh"
_CLOUDRON_RELEASE_MERGE_GUARD_DIR="${TEST_ROOT}/fake"
export FAKE_CALLS="${TEST_ROOT}/fake-calls"
: >"$FAKE_CALLS"
if FAKE_AUTHORIZED=false cloudron_release_merge_guard owner/app 7 "$HEAD_SHA" ',release-approval-required,'; then exit 1; fi
grep -qx 'cancel-auto-merge owner/app 7' "$FAKE_CALLS" || exit 1
: >"$FAKE_CALLS"
FAKE_AUTHORIZED=true cloudron_release_merge_guard owner/app 7 "$HEAD_SHA" ',release-approval-required,'
if grep -q 'cancel-auto-merge' "$FAKE_CALLS"; then exit 1; fi
printf 'PASS labelled authorization failure cancels native auto-merge\n'

# GH#43242: exercise the stage loop, including a stale red rollup whose
# exact-head preflight turns green. Neither case may reach approval/merge.
(
	export HOME="$TEST_ROOT/home" LOGFILE="$TEST_ROOT/pulse.log"
	mkdir -p "$HOME"
	# shellcheck source=../pulse-merge.sh
	source "$SOURCE_DIR/pulse-merge.sh"
	_CLOUDRON_RELEASE_MERGE_GUARD_DIR="${TEST_ROOT}/fake"
	export FAKE_AUTHORIZED=false
	_pulse_merge_queue_begin_object() { return 0; }
	_pulse_merge_queue_finish() { return 0; }
	_pmp_is_protected_release_pr() { return 1; }
	manual_release_hold_check() { return 0; }
	aidevops_pr_base_merge_guard() { return 0; }
	_worker_briefed_retire_empty_base_merged_pr() { return 1; }
	_pmp_stage_review_and_gates() { return 10; }
	_pr_required_checks_pass() { return 0; }
	_pmp_record_negative_verdict() { printf '%s\n' "$3" >>"$FAKE_CALLS"; return 0; }
	_pulse_merge_preflight_snapshot_gate() {
		printf 'snapshot\n' >>"$FAKE_CALLS"
		[[ "$fresh" == green ]] && return 0
		_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON='[{"name":"catalog / preflight"}]'
		return 1
	}
	_pulse_merge_maybe_dispatch_preflight_remediation() { return 0; }
	_route_pr_to_fix_worker() { printf 'route %s %s\n' "$4" "$8" >>"$FAKE_CALLS"; return 0; }
	_attempt_existing_auto_merge_behind_update_branch() { exit 1; }
	_pmp_stage_admin_merge() { exit 1; }
	red=$(jq -cn --arg sha "$HEAD_SHA" '{number:7,state:"OPEN",mergeable:"MERGEABLE",reviewDecision:"APPROVED",
		headRefOid:$sha,labels:[{name:"release-approval-required"}],statusCheckRollup:[{conclusion:"FAILURE"}]}')
	for fresh in red green; do
		: >"$FAKE_CALLS"
		rc=0
		_process_single_ready_pr owner/app "$red" || rc=$?
		[[ "$rc" == 1 ]]
		grep -qx 'cancel-auto-merge owner/app 7' "$FAKE_CALLS"
		grep -qx snapshot "$FAKE_CALLS"
		if grep -qx cloudron_release_held "$FAKE_CALLS"; then exit 1; fi
		if [[ "$fresh" == red ]]; then
			grep -qx "route ci $HEAD_SHA" "$FAKE_CALLS"
		elif grep -q '^route ' "$FAKE_CALLS"; then
			exit 1
		fi
	done
	: >"$FAKE_CALLS"
	rc=0
	_process_single_ready_pr owner/app "${red/FAILURE/SUCCESS}" || rc=$?
	[[ "$rc" == 1 ]]
	grep -qx cloudron_release_held "$FAKE_CALLS"
	if grep -qx snapshot "$FAKE_CALLS"; then exit 1; fi
)
printf 'PASS Cloudron repair is independent of merge authority\n'
