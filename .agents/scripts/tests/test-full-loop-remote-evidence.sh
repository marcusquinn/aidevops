#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="${SCRIPT_DIR}/.."
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "${ROOT}/bin" "${ROOT}/helpers"
cp "${SCRIPTS_DIR}/project-node-runtime.sh" "${ROOT}/helpers/"

cat >"${ROOT}/helpers/review-bot-gate-helper.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${REVIEW_GATE_TEST_RESULT:-PASS}"
exit 0
STUB
chmod +x "${ROOT}/helpers/review-bot-gate-helper.sh"

cat >"${ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
	state="OPEN"
	is_draft=false
	review_decision="APPROVED"
	case "${GH_TEST_MODE:-pass}" in
		draft) is_draft=true ;;
		changes) review_decision="CHANGES_REQUESTED" ;;
		closed) state="CLOSED" ;;
		readiness-cooldown)
			printf '%s\n' '[gh-cooldown] secondary-rate-limit active=true skip=read expires_at=1893456000' >&2
			exit 75 ;;
		readiness-ramp)
			printf '%s\n' '[gh-cooldown] read-ramp active=true phase=cooldown-recovery budget_per_minute=60 action=defer' >&2
			exit 75 ;;
		readiness-local)
			printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=1893456000 reason="fixture wait"' >&2
			exit 75 ;;
		readiness-timeout) exit 124 ;;
		readiness-api-error)
			printf '%s\n' 'HTTP 503: service unavailable' >&2
			exit 1 ;;
		readiness-missing-cost)
			printf '{"data":{"repository":{"pullRequest":{"state":"OPEN","isDraft":false,"reviewDecision":"APPROVED","headRefOid":"abc123","headRefName":"remote-branch"}}}}\n'
			exit 0
			;;
		readiness-errors)
			printf '%s\n' '{"data":{"repository":{"pullRequest":{"state":"OPEN","isDraft":false,"reviewDecision":"APPROVED","headRefOid":"abc123","headRefName":"remote-branch"}},"rateLimit":{"cost":1}},"errors":[{"message":"partial"}]}'
			exit 0
			;;
	esac
	printf '{"data":{"repository":{"pullRequest":{"state":"%s","isDraft":%s,"reviewDecision":"%s","headRefOid":"abc123","headRefName":"remote-branch"}},"rateLimit":{"cost":1}}}\n' \
		"$state" "$is_draft" "$review_decision"
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/testorg/testrepo" ]]; then
	if [[ "${GH_TEST_MODE:-pass}" == "api-error" ]]; then
		printf '%s\n' 'HTTP 503: service unavailable' >&2
		exit 1
	fi
	printf '%s\n' 'main'
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/testorg/testrepo/pulls/42" ]]; then
	printf '%s\n' 'main'
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == *"/protection/required_status_checks" ]]; then
	if [[ "${GH_TEST_MODE:-pass}" == "cli-no-required" ]]; then
		printf '%s\n' 'gh: HTTP 403: branch protection unavailable' >&2
		exit 1
	fi
	if [[ "${GH_TEST_MODE:-pass}" == "no-required" || "${GH_TEST_MODE:-pass}" == protected404-* ]]; then
		printf '%s\n' 'gh: HTTP 404: Not Found' >&2
		exit 1
	fi
	if [[ "${GH_TEST_MODE:-pass}" == "missing-required" ]]; then
		printf '%s\n' '{"contexts":["required-ci","late-gate"]}'
		exit 0
	fi
	printf '%s\n' '{"contexts":["required-ci"]}'
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/testorg/testrepo/branches/main" ]]; then
	if [[ "${GH_TEST_MODE:-pass}" == "no-required" ]]; then
		printf '%s\n' '{"protected":false}'
	elif [[ "${GH_TEST_MODE:-pass}" == "missing-required" ]]; then
		printf '%s\n' '{"protected":true,"protection":{"required_status_checks":{"contexts":["required-ci","late-gate"]}}}'
	else
		printf '%s\n' '{"protected":true,"protection":{"required_status_checks":{"contexts":["required-ci"]}}}'
	fi
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "--paginate" && "${3:-}" == "repos/testorg/testrepo/commits/abc123/check-runs"* ]]; then
	case "${GH_TEST_MODE:-pass}" in
		rollup-pass) printf '%s\n' '{"id":1,"name":"required-ci","status":"completed","conclusion":"success","head_sha":"abc123"}' ;;
		rollup-failure) printf '%s\n' '{"id":1,"name":"required-ci","status":"completed","conclusion":"failure","head_sha":"abc123"}' ;;
		rollup-pending) printf '%s\n' '{"id":1,"name":"required-ci","status":"in_progress","conclusion":null,"head_sha":"abc123"}' ;;
		rollup-wrong-head) printf '%s\n' '{"id":1,"name":"required-ci","status":"completed","conclusion":"success","head_sha":"other"}' ;;
		rollup-error) printf '%s\n' 'HTTP 503: service unavailable' >&2; exit 1 ;;
	esac
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/testorg/testrepo/rulesets" ]]; then
	printf '%s\n' '[]'
	exit 0
fi
if [[ "${1:-}" == "pr" && "${2:-}" == "checks" ]]; then
	case "${GH_TEST_MODE:-pass}" in
		pending)
			printf '%s\n' '[{"name":"required-ci","state":"IN_PROGRESS","bucket":"pending"}]'
			exit 8
			;;
		no-required)
			printf '%s\n' 'required-check CLI must not run when configuration has no contexts' >&2
			exit 99
			;;
		cli-no-required)
			printf "%s\n" "no required checks reported on the 'remote-branch' branch" >&2
			exit 1
			;;
		api-error)
			printf '%s\n' 'HTTP 503: service unavailable' >&2
			exit 1
			;;
		changed-wording)
			printf "%s\n" "no required checks configured for the 'remote-branch' branch" >&2
			exit 1
			;;
		malformed)
			printf '%s\n' 'not-json'
			exit 0
			;;
		empty-array)
			printf '%s\n' '[]'
			exit 0
			;;
		*)
			printf '%s\n' '[{"name":"required-ci","state":"SUCCESS","bucket":"pass"}]'
			exit 0
			;;
	esac
fi
if [[ "${1:-}" == "pr" && "${2:-}" == "view" && " $* " == *" --jq "* ]]; then
	printf '%s\n' 'abc123'
	exit 0
fi
case "${GH_TEST_MODE:-pass}" in
	draft) printf '%s\n' '{"state":"OPEN","isDraft":true,"reviewDecision":"","headRefOid":"abc123","headRefName":"remote-branch","statusCheckRollup":[]}' ;;
	optional-cancelled) printf '%s\n' '{"state":"OPEN","isDraft":false,"reviewDecision":"APPROVED","headRefOid":"abc123","headRefName":"remote-branch","statusCheckRollup":[{"name":"old-optional","status":"COMPLETED","conclusion":"CANCELLED"}]}' ;;
	changes) printf '%s\n' '{"state":"OPEN","isDraft":false,"reviewDecision":"CHANGES_REQUESTED","headRefOid":"abc123","headRefName":"remote-branch","statusCheckRollup":[]}' ;;
	closed) printf '%s\n' '{"state":"CLOSED","isDraft":false,"reviewDecision":"","headRefOid":"abc123","headRefName":"remote-branch","statusCheckRollup":[]}' ;;
	*) printf '%s\n' '{"state":"OPEN","isDraft":false,"reviewDecision":"APPROVED","headRefOid":"abc123","headRefName":"remote-branch","statusCheckRollup":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}' ;;
esac
exit 0
STUB
chmod +x "${ROOT}/bin/gh"

run_gate() {
	local mode="$1"
	local output_mode="${2:-quiet}"
	local runner="${ROOT}/runner-${mode}.sh"
	cat >"$runner" <<RUNNER
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR='${ROOT}/helpers'
print_error() { printf 'ERROR %s\n' "\$*"; return 0; }
print_info() { printf 'INFO %s\n' "\$*"; return 0; }
print_warning() { return 0; }
print_success() { return 0; }
source '${SCRIPTS_DIR}/full-loop-helper-commit.sh'
FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS=()
_merge_collect_external_authority_gaps() {
	FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS=()
	return 0
}
review_thread_gate_unresolved_bot_count() {
	printf '0\n'
	return 0
}
gh_pr_checks_exact_json() {
	local repo_slug="\$1"
	local pr_number="\$2"
	local selection_mode="\$3"
	: "\$repo_slug" "\$pr_number" "\$selection_mode"
	case "\${GH_TEST_MODE:-pass}" in
		required-skipped)
			printf '%s\n' '[{"name":"required-ci","state":"SKIPPED","bucket":"skipping"}]'
			return 0
			;;
		required-cancelled)
			printf '%s\n' '[{"name":"required-ci","state":"CANCELLED","bucket":"cancel"}]'
			return 0
			;;
		required-failure | protected404-failure)
			printf '%s\n' '[{"name":"required-ci","state":"FAILURE","bucket":"fail"}]'
			return 0
			;;
		skipped-unknown-state)
			printf '%s\n' '[{"name":"required-ci","state":"UNKNOWN","bucket":"skipping"}]'
			return 0
			;;
		skipped-missing-state)
			printf '%s\n' '[{"name":"required-ci","bucket":"skipping"}]'
			return 0
			;;
		skipped-wrong-bucket)
			printf '%s\n' '[{"name":"required-ci","state":"SKIPPED","bucket":"unknown"}]'
			return 0
			;;
		pending-with-skipped)
			printf '%s\n' '[{"name":"required-ci","state":"SKIPPED","bucket":"skipping"},{"name":"required-pending","state":"IN_PROGRESS","bucket":"pending"}]'
			return 8
			;;
		pending | protected404-pending)
			printf '%s\n' '[{"name":"required-ci","state":"IN_PROGRESS","bucket":"pending"}]'
			return 8
			;;
		no-required)
			printf '%s\n' 'exact check helper must not run when configuration has no contexts' >&2
			return 99
			;;
		cli-no-required | rollup-*)
			printf "%s\n" "no required checks reported on the 'remote-branch' branch" >&2
			return 1
			;;
		api-error)
			printf '%s\n' 'exact check read unavailable' >&2
			return 2
			;;
		cooldown)
			printf '%s\n' 'gh_pr_checks_exact_json: error_kind=github-api-cooldown expires_at=1893456000 operation=pull-request-identity-read' >&2
			return 2
			;;
		read-deferred)
			printf '%s\n' 'gh_pr_checks_exact_json: error_kind=github-api-read-deferred operation=pull-request-identity-read' >&2
			return 2
			;;
		changed-wording)
			printf "%s\n" "no required checks configured for the 'remote-branch' branch" >&2
			return 1
			;;
		malformed)
			printf '%s\n' 'not-json'
			return 0
			;;
		empty-array)
			printf '%s\n' '[]'
			return 0
			;;
		*)
			printf '%s\n' '[{"name":"required-ci","state":"SUCCESS","bucket":"pass"}]'
			return 0
			;;
	esac
}
# GH#39227: exact-head snapshot for the non-required check gate.
_pmrc_snapshot_checks_with_retry() {
	printf '%s\n' '[{"name":"required-ci","status":"completed","conclusion":"success"}]'
	return 0
}
gate_rc=0
cmd_pre_merge_gate 42 testorg/testrepo || gate_rc=\$?
printf 'CHECK_STATUS=%s\n' "\${FULL_LOOP_PR_CHECK_STATUS:-unset}"
printf 'CHECK_EVIDENCE=%s\n' "\${FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE:-unset}"
exit "\$gate_rc"
RUNNER
	chmod +x "$runner"
	if [[ "$output_mode" == "visible" ]]; then
		GH_TEST_MODE="$mode" REVIEW_GATE_TEST_RESULT="${REVIEW_GATE_TEST_RESULT:-PASS}" \
			PATH="${ROOT}/bin:$PATH" bash "$runner"
	else
		GH_TEST_MODE="$mode" REVIEW_GATE_TEST_RESULT="${REVIEW_GATE_TEST_RESULT:-PASS}" \
			PATH="${ROOT}/bin:$PATH" bash "$runner" >/dev/null 2>&1
	fi
	return $?
}

run_gate pass visible || {
	printf 'FAIL terminal remote evidence was rejected\n'
	exit 1
}
printf 'PASS terminal remote evidence is accepted\n'

run_gate required-skipped || {
	printf 'FAIL completed skipped required check was rejected\n'
	exit 1
}
printf 'PASS completed skipped required check is accepted\n'

REVIEW_GATE_TEST_RESULT=PASS_ADVISORY run_gate pass || {
	printf 'FAIL advisory-default review result was rejected\n'
	exit 1
}
printf 'PASS advisory-default review result is accepted\n'

run_gate optional-cancelled || {
	printf 'FAIL cancelled optional history blocked passing required checks\n'
	exit 1
}
printf 'PASS cancelled optional history does not override passing required checks\n'

run_gate no-required || {
	printf 'FAIL explicit no-required-checks evidence was rejected\n'
	exit 1
}
printf 'PASS explicit no-required-checks evidence reaches the review-bot gate\n'

if run_gate cli-no-required; then
	printf 'FAIL positive requirements with an empty rollup were inferred absent\n'
	exit 1
fi
printf 'PASS positive requirements are not inferred absent from an empty rollup\n'

rollup_output=$(run_gate rollup-pass visible 2>&1) || {
	printf 'FAIL exact-head check-runs for positive requirements were rejected: %s\n' "$rollup_output"
	exit 1
}
if [[ "$rollup_output" != *"CHECK_EVIDENCE=required-checks-pass"* || "$rollup_output" == *"no required checks are configured"* ]]; then
	printf 'FAIL empty-rollup success lost positive evidence: %s\n' "$rollup_output"
	exit 1
fi
printf 'PASS empty rollup with passing exact-head check-runs is ready\n'

for mode in rollup-failure rollup-pending rollup-wrong-head rollup-error; do
	if run_gate "$mode"; then
		printf 'FAIL empty rollup granted readiness: %s\n' "$mode"
		exit 1
	fi
	printf 'PASS empty rollup does not grant readiness: %s\n' "$mode"
done

for mode in protected404-pass protected404-pending protected404-failure; do
	fallback_rc=0
	fallback_output=$(run_gate "$mode" visible 2>&1) || fallback_rc=$?
	expected_status="terminal-success"
	case "$mode" in
	protected404-pending) expected_status="pending" ;;
	protected404-failure) expected_status="terminal-failure" ;;
	esac
	if [[ "$fallback_output" == *"CHECK_EVIDENCE=required-checks-pass"* &&
		"$fallback_output" == *"CHECK_STATUS=${expected_status}"* &&
		"$fallback_output" != *"no required checks are configured"* ]] && {
		[[ "$mode" == protected404-pass && "$fallback_rc" -eq 0 ]] ||
			[[ "$mode" != protected404-pass && "$fallback_rc" -ne 0 ]];
	}; then
		printf 'PASS settings 404 preserves full-loop check evidence: %s\n' "$mode"
	else
		printf 'FAIL settings 404 lost check evidence: %s rc=%s output=%s\n' "$mode" "$fallback_rc" "$fallback_output"
		exit 1
	fi
done

for mode in draft pending required-cancelled required-failure skipped-unknown-state skipped-missing-state skipped-wrong-bucket changes closed api-error changed-wording malformed empty-array readiness-missing-cost readiness-errors; do
	if run_gate "$mode"; then
		printf 'FAIL unsafe remote state was accepted: %s\n' "$mode"
		exit 1
	fi
	printf 'PASS unsafe remote state is blocked: %s\n' "$mode"
done

pending_rc=0
pending_output=$(run_gate pending-with-skipped visible 2>&1) || pending_rc=$?
if [[ "$pending_rc" -ne 0 && "$pending_output" == *"CHECK_STATUS=pending"* &&
	"$pending_output" == *"no repair action is eligible"* ]]; then
	printf 'PASS skipped checks do not turn pending checks into terminal failures\n'
else
	printf 'FAIL mixed skipped/pending evidence lost its classification: rc=%s output=%s\n' "$pending_rc" "$pending_output"
	exit 1
fi

# GH#38914: a required context whose job has not been created yet is absent
# from a non-empty rollup. The passing subset must not grant readiness.
missing_rc=0
missing_output=$(run_gate missing-required visible 2>&1) || missing_rc=$?
if [[ "$missing_rc" -ne 0 && "$missing_output" == *"CHECK_STATUS=pending"* &&
	"$missing_output" == *"not yet reported at the PR head: late-gate"* &&
	"$missing_output" == *"no repair action is eligible"* ]]; then
	printf 'PASS unreported required contexts keep readiness pending\n'
else
	printf 'FAIL unreported required context granted readiness: rc=%s output=%s\n' "$missing_rc" "$missing_output"
	exit 1
fi

cooldown_rc=0
cooldown_output=$(run_gate cooldown visible 2>&1) || cooldown_rc=$?
if [[ "$cooldown_rc" -ne 0 && "$cooldown_output" == *"GitHub API cooldown is active until epoch 1893456000"* ]]; then
	printf 'PASS cooldown evidence remains truthful through the readiness gate\n'
else
	printf 'FAIL cooldown evidence was collapsed: rc=%s output=%s\n' "$cooldown_rc" "$cooldown_output"
	exit 1
fi

deferred_rc=0
deferred_output=$(run_gate read-deferred visible 2>&1) || deferred_rc=$?
if [[ "$deferred_rc" -ne 0 && "$deferred_output" == *"CHECK_STATUS=api-deferred"* &&
	"$deferred_output" == *"GitHub API read capacity is deferred"* &&
	"$deferred_output" != *"required-check evidence is indeterminate"* ]]; then
	printf 'PASS local read admission deferral stays distinct from CI failure and malformed evidence\n'
else
	printf 'FAIL read admission deferral lost its classification: rc=%s output=%s\n' "$deferred_rc" "$deferred_output"
	exit 1
fi

for mode in readiness-cooldown readiness-ramp readiness-local readiness-timeout readiness-api-error; do
	readiness_rc=0
	readiness_output=$(run_gate "$mode" visible 2>&1) || readiness_rc=$?
	[[ "$readiness_rc" -ne 0 ]] || {
		printf 'FAIL readiness failure passed: %s\n' "$mode"
		exit 1
	}
	case "$mode" in
	readiness-cooldown)
		[[ "$readiness_output" == *CHECK_STATUS=api-deferred* && "$readiness_output" == *'until epoch 1893456000'* ]]
		;;
	readiness-ramp)
		[[ "$readiness_output" == *CHECK_STATUS=api-deferred* && "$readiness_output" == *'recovery/admission'* ]]
		;;
	readiness-local)
		[[ "$readiness_output" == *CHECK_STATUS=api-deferred* && "$readiness_output" == *retry_at=1893456000* ]]
		;;
	readiness-timeout)
		[[ "$readiness_output" == *CHECK_STATUS=indeterminate* && "$readiness_output" == *'timed out'* ]]
		;;
	readiness-api-error)
		[[ "$readiness_output" == *CHECK_STATUS=indeterminate* && "$readiness_output" == *'exit 1'* ]]
		;;
	esac || {
		printf 'FAIL readiness evidence lost: %s\n' "$readiness_output"
		exit 1
	}
	printf 'PASS readiness preserves typed failure: %s\n' "$mode"
done

# GH#40991: review-thread and closure-metadata reads refused by the read ramp
# are deferrals, not bot findings or missing metadata; genuine failures keep
# their original messages.
cat >"${ROOT}/runner-ramp-gates.sh" <<RUNNER
#!/usr/bin/env bash
set -uo pipefail
SCRIPT_DIR='${ROOT}/helpers'
print_error() { printf 'ERROR %s\n' "\$*"; return 0; }
print_info() { printf 'INFO %s\n' "\$*"; return 0; }
print_warning() { return 0; }
print_success() { return 0; }
source '${SCRIPTS_DIR}/full-loop-helper-commit.sh'
source '${SCRIPTS_DIR}/full-loop-helper-merge-policy.sh'
source '${SCRIPTS_DIR}/review-thread-gate-lib.sh'
ramp='[gh-cooldown] read-ramp active=true phase=cooldown-recovery budget_per_minute=60 action=defer'
_flm_gh_read() {
	[[ "\${RAMP_MODE:-}" == ramp ]] && printf '%s\n' "\$ramp" >&2
	[[ "\${RAMP_MODE:-}" == genuine ]] && printf '%s\n' 'HTTP 503: service unavailable' >&2
	return 75
}
FULL_LOOP_PRE_MERGE_BLOCKER_KIND=""
case "\$1" in
	thread) _full_loop_enforce_review_thread_gate 1 test/repo || _merge_report_pre_merge_gate_failure ;;
	closure) _merge_check_closure_metadata 1 test/repo || true ;;
esac
printf 'KIND=%s\n' "\$FULL_LOOP_PRE_MERGE_BLOCKER_KIND"
RUNNER
for gate in thread closure; do
	ramp_out=$(PATH="${ROOT}/bin:$PATH" GH_TEST_MODE=readiness-ramp RAMP_MODE=ramp bash "${ROOT}/runner-ramp-gates.sh" "$gate" 2>&1)
	if [[ "$ramp_out" != *'Merge deferred by GitHub read admission'* ||
		"$ramp_out" == *'unable to verify review-bot threads'* ||
		"$ramp_out" == *'closing-reference metadata unavailable'* ||
		"$ramp_out" == *'Address bot findings'* ]]; then
		printf 'FAIL read-ramp deferral misclassified for %s gate: %s\n' "$gate" "$ramp_out"
		exit 1
	fi
	[[ "$gate" != thread || "$ramp_out" == *'KIND=github-api-read-deferred'* ]] || {
		printf 'FAIL thread gate blocker kind lost: %s\n' "$ramp_out"
		exit 1
	}
	genuine_out=$(PATH="${ROOT}/bin:$PATH" GH_TEST_MODE=readiness-api-error RAMP_MODE=genuine bash "${ROOT}/runner-ramp-gates.sh" "$gate" 2>&1)
	if [[ "$genuine_out" == *'Merge deferred'* ||
		("$genuine_out" != *'unable to verify review-bot threads'* && "$genuine_out" != *'closing-reference metadata unavailable'*) ]]; then
		printf 'FAIL genuine read failure lost its message for %s gate: %s\n' "$gate" "$genuine_out"
		exit 1
	fi
	printf 'PASS read-ramp deferral classified for %s gate\n' "$gate"
done

# Bound waits by the deadline; only earlier boundaries permit another attempt.
cat >"${ROOT}/runner-ramp-deadline.sh" <<RUNNER
#!/usr/bin/env bash
set -uo pipefail
source '${SCRIPTS_DIR}/full-loop-helper-merge-transport.sh'
print_info() { printf '%s\n' "\$*"; return 0; }
date() { printf '%s\n' "\$TEST_NOW"; return 0; }
sleep() { local duration="\$1"; SECONDS=\$((SECONDS + duration)); printf 'SLEPT\n' >&2; return 0; }
gate() {
	if [[ -f '${ROOT}/retried' ]]; then
		printf 'RETRIED\n'
		return 0
	fi
	touch '${ROOT}/retried'
	printf '%s\n' '[gh-cooldown] read-ramp active=true action=defer' >&2
	return 75
}
AIDEVOPS_MERGE_ADMISSION_BUDGET_SECONDS=10
_merge_with_admission_retry gate
RUNNER
for now in 1 50 59; do
	rm -f "${ROOT}/retried"
	deadline_rc=0
	deadline_out=$(TEST_NOW="$now" bash "${ROOT}/runner-ramp-deadline.sh" 2>&1) || deadline_rc=$?
	if [[ "$now" == 59 ]]; then
		[[ "$deadline_rc" -eq 0 && "$deadline_out" == *SLEPT* && "$deadline_out" == *RETRIED* ]] || {
			printf 'FAIL boundary before deadline did not retry: %s\n' "$deadline_out"
			exit 1
		}
	elif [[ "$now" == 50 ]]; then
		# The shared admission wait is inclusive, but no retry runs at expiry.
		[[ "$deadline_rc" -eq 75 && "$deadline_out" == *SLEPT* && "$deadline_out" != *RETRIED* ]] || {
			printf 'FAIL inclusive deadline wait retried after expiry: %s\n' "$deadline_out"
			exit 1
		}
	else
		[[ "$deadline_rc" -eq 75 && "$deadline_out" != *SLEPT* && "$deadline_out" != *RETRIED* ]] || {
			printf 'FAIL boundary at/beyond deadline did not return immediately: %s\n' "$deadline_out"
			exit 1
		}
	fi
done
printf 'PASS read-ramp deadline preserves only useful waits\n'

# A process logs its first ramp refusal only. Subsequent silent exit-75
# refusals must retain that evidence without masking success or real failures.
cat >"${ROOT}/runner-ramp-repeat.sh" <<RUNNER
#!/usr/bin/env bash
set -uo pipefail
source '${SCRIPTS_DIR}/full-loop-helper-merge-transport.sh'
source '${SCRIPTS_DIR}/shared-gh-secondary-cooldown.sh'
print_info() { return 0; }
date() { printf '59\n'; return 0; }
sleep() { return 0; }
AIDEVOPS_GH_READ_RAMP_BUDGET=60
_GH_SECONDARY_COOLDOWN_LOGGED_RAMP=1
calls=0
gate() {
	calls=\$((calls + 1))
	if [[ "\$calls" -eq 1 ]]; then
		_gh_secondary_read_ramp_log_deferred fixture
		return 75
	fi
	case "\$REPEAT_MODE" in
		silent) _gh_secondary_read_ramp_log_deferred fixture; return 75 ;;
		success) printf 'SUCCESS\n'; return 0 ;;
		error) printf 'HTTP 503\n' >&2; return 1 ;;
		empty-error) return 1 ;;
	esac
	return 1
}
AIDEVOPS_MERGE_ADMISSION_BUDGET_SECONDS=10
repeat_rc=0
_merge_with_admission_retry gate || repeat_rc=\$?
# Recovery must not reset the caller's ordinary per-process suppression.
[[ "\$_GH_SECONDARY_COOLDOWN_LOGGED_RAMP" -eq 1 ]] || exit 99
exit "\$repeat_rc"
RUNNER
for repeat_mode in silent success error empty-error; do
	repeat_rc=0
	repeat_out=$(REPEAT_MODE="$repeat_mode" bash "${ROOT}/runner-ramp-repeat.sh" 2>&1) || repeat_rc=$?
	if [[ "$repeat_mode" == silent ]]; then
		[[ "$repeat_rc" -eq 75 && "$repeat_out" == *'read-ramp active=true'* ]] || {
			printf 'FAIL repeated ramp refusal lost evidence: %s\n' "$repeat_out"
			exit 1
		}
	else
		[[ "$repeat_out" != *'read-ramp active=true'* ]] || {
			printf 'FAIL stale ramp evidence masked %s: %s\n' "$repeat_mode" "$repeat_out"
			exit 1
		}
		if [[ "$repeat_mode" == success ]]; then
			[[ "$repeat_rc" -eq 0 && "$repeat_out" == *SUCCESS* ]] || exit 1
		else
			[[ "$repeat_rc" -eq 1 ]] || exit 1
		fi
	fi
done
printf 'PASS repeated ramp refusals preserve evidence without masking other outcomes\n'

# Regression: review-bot-gate local-admission deferral must classify as
# github-api-read-deferred (not a hard review-bot failure) so
# _merge_pre_merge_gate_with_admission_retry waits and retries cleanly.
cat >"${ROOT}/runner-rbg-admission.sh" <<RUNNER
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="${SCRIPTS_DIR}"
source "${SCRIPTS_DIR}/shared-constants.sh"
source "${SCRIPTS_DIR}/full-loop-helper-commit.sh"
source "${SCRIPTS_DIR}/full-loop-helper-merge-transport.sh"
source "${SCRIPTS_DIR}/full-loop-helper-merge-policy.sh"
sleep() { return 0; }
calls=0
_full_loop_verify_pr_readiness() { return 0; }
_full_loop_enforce_review_thread_gate() { return 0; }
_full_loop_report_external_authority_preflight() { return 0; }
cat >"${ROOT}/fake-rbg-admission.sh" <<'RBG'
#!/usr/bin/env bash
count_file="${ROOT}/rbg-admission-count"
n=0
[[ -f "\$count_file" ]] && read -r n <"\$count_file"
n=\$((n + 1))
printf '%s\n' "\$n" >"\$count_file"
if [[ "\$n" -eq 1 ]]; then
	retry_at=\$(( \$(date +%s) + 2 ))
	printf 'WAITING\n'
	printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' "\$retry_at" >&2
	exit 75
fi
printf 'PASS\n'
exit 0
RBG
chmod +x "${ROOT}/fake-rbg-admission.sh"
_full_loop_review_bot_gate_helper_path() { printf '%s\n' "${ROOT}/fake-rbg-admission.sh"; return 0; }
rm -f "${ROOT}/rbg-admission-count"
_merge_pre_merge_gate_with_admission_retry 42 owner/repo
[[ "\$(cat "${ROOT}/rbg-admission-count")" == "2" ]] || exit 91
RUNNER
rbg_adm_rc=0
rbg_adm_out=$(bash "${ROOT}/runner-rbg-admission.sh" 2>&1) || rbg_adm_rc=$?
[[ "$rbg_adm_rc" -eq 0 && "$rbg_adm_out" == *'PASS — safe to merge PR #42'* ]] || {
	printf 'FAIL review-bot-gate admission retry did not recover (rc=%s): %s\n' "$rbg_adm_rc" "$rbg_adm_out"
	exit 1
}
printf 'PASS review-bot-gate local-admission deferral retries cleanly\n'

# Regression (GH#42119, GH#42418): full-loop-helper.sh delivery commands default
# AIDEVOPS_GH_ADMISSION_CLASS to delivery while preserving explicit overrides.
# shellcheck disable=SC2016
delivery_check=$(unset AIDEVOPS_GH_ADMISSION_CLASS; bash -c '
	eval "$(sed -n "/^main()/,/^}/p" "${1}/full-loop-helper.sh")"
	cmd_start() { printf "start=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	cmd_commit_and_pr() { printf "commit-and-pr=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	cmd_pre_merge_gate() { printf "pre-merge-gate=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	cmd_wait_checks() { printf "wait-checks=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	cmd_verify_runtime() { printf "verify-runtime=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	cmd_merge() { printf "merge=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	cmd_status() { printf "status=%s\n" "${AIDEVOPS_GH_ADMISSION_CLASS:-}"; return 0; }
	for sub in start commit-and-pr create-pr pre-merge-gate wait-checks verify-runtime merge status; do
		(unset AIDEVOPS_GH_ADMISSION_CLASS; main "$sub" 42 owner/repo)
	done
	(export AIDEVOPS_GH_ADMISSION_CLASS=background; main start 42 owner/repo)
' _ "$SCRIPTS_DIR")
expected_delivery_check=$'start=delivery\ncommit-and-pr=delivery\ncommit-and-pr=delivery\npre-merge-gate=delivery\nwait-checks=delivery\nverify-runtime=delivery\nmerge=delivery\nstatus=\nstart=background'
[[ "$delivery_check" == "$expected_delivery_check" ]] || {
	printf 'FAIL full-loop-helper.sh delivery admission defaults mismatch:\ngot:\n%s\nexpected:\n%s\n' "$delivery_check" "$expected_delivery_check"
	exit 1
}
printf 'PASS full-loop-helper.sh delivery commands default AIDEVOPS_GH_ADMISSION_CLASS=delivery and preserve overrides\n'

exit 0
