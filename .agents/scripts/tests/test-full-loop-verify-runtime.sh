#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression coverage for GH#39639: verify-runtime records runtime-verified
# evidence for a non-author verifier, every refusal precedes every write, and
# hold-for-review is lifted only for a trusted runtime-pending-only scope
# recorded for the current label application.

set -uo pipefail

TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
SCRIPT_DIR_TEST="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
unset HEADLESS FULL_LOOP_HEADLESS AIDEVOPS_HEADLESS OPENCODE_HEADLESS CLAUDE_HEADLESS \
	GITHUB_ACTIONS WORKER_ISSUE_NUMBER WORKER_REPO_SLUG

print_error() { printf 'ERROR %s\n' "$1" >&2; return 0; }
print_info() { printf 'INFO %s\n' "$1" >&2; return 0; }
print_warning() { printf 'WARN %s\n' "$1" >&2; return 0; }
print_success() { printf 'OK %s\n' "$1" >&2; return 0; }
detect_session_origin() { printf 'interactive\n'; return 0; }
git() { "$TEST_NATIVE_GIT" "$@"; return $?; }

check() {
	local name="$1"
	local condition_rc="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$condition_rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s\n' "$name"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# shellcheck source=../full-loop-helper-risk.sh
source "${SCRIPT_DIR_TEST}/full-loop-helper-risk.sh"
# shellcheck source=../full-loop-helper-commit.sh
source "${SCRIPT_DIR_TEST}/full-loop-helper-commit.sh"
# shellcheck disable=SC2312
eval "$(sed -n '/^_merge_closing_refs_have_repository() {/,/^}/p;/^_merge_linked_issue_numbers() {/,/^}/p;/^_merge_linked_cross_repo_references() {/,/^}/p' \
	"${SCRIPT_DIR_TEST}/full-loop-helper-merge.sh")"
# shellcheck source=../full-loop-helper-verify-runtime.sh
source "${SCRIPT_DIR_TEST}/full-loop-helper-verify-runtime.sh"

REPO_DIR="${TEST_ROOT}/repo"
git init -q "$REPO_DIR" && cd "$REPO_DIR" || exit 1
git -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m init || exit 1
LOCAL_HEAD=$(git rev-parse HEAD)
OTHER_HEAD="0123456789abcdef0123456789abcdef01234567"
WRITES="${TEST_ROOT}/writes.log"
ASSOCIATIONS="${TEST_ROOT}/associations.log"
PR_READS="${TEST_ROOT}/pr-reads"
LABELED_AT="2026-11-21T00:00:00Z"
DEFAULT_CLOSING='[{"number":42,"repository":{"owner":{"login":"owner"},"name":"repo"}}]'

pending_reason="runner has no Stripe sandbox; unit tests pass"
PENDING_BODY=$(_build_pr_body "42" "Credential rotation" "$pending_reason" "src/auth.sh" \
	"<!-- aidevops:sig -->" "Resolves" "Critical" "runtime-pending")
SELF_BODY=$(_build_pr_body "42" "Docs" "read the diff" "README.md" \
	"<!-- aidevops:sig -->" "Resolves" "Low" "self-assessed")
# commit-and-pr refuses to generate a Critical self-assessed body, so this is
# the hand-edited form that merge refuses and verify-runtime must repair.
SELF_CRITICAL_BODY=$(printf '%s' "$PENDING_BODY" |
	sed 's/^- \*\*Verification:\*\* runtime-pending —/- **Verification:** self-assessed —/')
EVIDENCE="Ran the rotation CLI against the Stripe test account; old key revoked, new key served 3 requests"
FINAL_EVIDENCE="${EVIDENCE} (verified at head ${LOCAL_HEAD:0:12} by @verifier)"

# A hold-scope record in the producer's envelope. Args: login scopes
# [association] [created_at].
marker() {
	local login="$1"
	local scopes="$2"
	local association="${3:-NONE}"
	local created="${4:-2026-11-21T00:00:05Z}"
	jq -cn --arg l "$login" --arg a "$association" --arg c "$created" \
		--arg b "$(_hold_scope_marker_body 7 owner/repo "$scopes")" \
		'[{created_at:$c, author_association:$a, user:{login:$l}, body:$b}]'
	return 0
}

label_event() {
	local created="$1"
	jq -cn --arg c "$created" '[{event:"labeled", created_at:$c, label:{name:"hold-for-review"}}]'
	return 0
}

reset_fixture() {
	FAKE_STATE="OPEN"
	FAKE_CROSS="false"
	FAKE_HEAD="$LOCAL_HEAD"
	FAKE_BODY="$PENDING_BODY"
	FAKE_LABELS="hold-for-review"
	FAKE_COMMENTS=$(marker trusted runtime-pending)
	FAKE_EVENTS=$(label_event "$LABELED_AT")
	FAKE_CLOSING="$DEFAULT_CLOSING"
	ISSUE_HISTORY='[]'
	ISSUE_STATE=open
	DRIFT_AFTER_PROBE=0
	WRITE_OK=1
	PR_ONLY_RC=1
	PR_ONLY_SLUG=""
	MOVE_HEAD_ON_EDIT=0
	MOVE_HEAD_ON_UNLABEL=0
	EDIT_AT_READ=""
	PENDING_AT_READ=""
	FAKE_COMPARE_FILES='[]'
	: >"$WRITES"
	: >"$ASSOCIATIONS"
	printf '0' >"$PR_READS"
	return 0
}

fake_pr_json() {
	jq -cn --arg state "$FAKE_STATE" --argjson cross "$FAKE_CROSS" --arg head "$FAKE_HEAD" \
		--arg body "$FAKE_BODY" --arg labels "$FAKE_LABELS" --argjson closing "$FAKE_CLOSING" '{
		state:$state, isCrossRepository:$cross, headRefOid:$head, headRefName:"feature/original", baseRefName:"main", author:{login:"worker-bot"},
		body:$body, labels:($labels | split(",") | map(select(. != "")) | map({name:.})),
		closingIssuesReferences:$closing}'
	return 0
}

# PR reads are counted in a file because callers read inside $(...).
# EDIT_AT_READ=N serves a maintainer-edited body from read N onward.
fake_pr_read() {
	local jq_filter="$1"
	local reads=0
	reads=$(($(<"$PR_READS") + 1))
	printf '%s' "$reads" >"$PR_READS"
	if [[ "$DRIFT_AFTER_PROBE" == 1 && "$reads" -gt 1 ]]; then
		FAKE_HEAD="$OTHER_HEAD"
	fi
	if [[ -n "$EDIT_AT_READ" && "$reads" -ge "$EDIT_AT_READ" ]]; then
		FAKE_BODY="${FAKE_BODY}"$'\n\nEdited by a maintainer after the read.'
	fi
	if [[ -n "$PENDING_AT_READ" && "$reads" -ge "$PENDING_AT_READ" ]]; then
		FAKE_BODY="$PENDING_BODY"
	fi
	if [[ -n "$jq_filter" ]]; then
		fake_pr_json | jq -r "$jq_filter"
	else
		fake_pr_json
	fi
	return 0
}

_flm_gh_read() {
	local jq_filter="" arg=""
	local -a args=("$@")
	local i=0
	while [[ "$i" -lt "${#args[@]}" ]]; do
		arg="${args[$i]}"
		[[ "$arg" == "--jq" ]] && jq_filter="${args[$((i + 1))]}"
		i=$((i + 1))
	done
	case "${args[1]}" in
	api)
		case "${args[2]}" in
		repos/owner/repo/issues/42) jq -nc --arg state "$ISSUE_STATE" '{number:42,state:$state}' ;;
		repos/owner/repo/issues/42/comments) printf '%s\n' "$ISSUE_HISTORY" ;;
		*/events) printf '%s' "$FAKE_EVENTS" ;;
		*/comments) printf '%s' "$FAKE_COMMENTS" ;;
		*/compare/*)
			jq -cn --arg base "$LOCAL_HEAD" --argjson files "${FAKE_COMPARE_FILES:-[]}" \
				'{merge_base_commit:{sha:$base}, files:($files | map(if type == "string" then {filename:.} else . end))}'
			;;
		*) return 1 ;;
		esac
		;;
	pr) fake_pr_read "$jq_filter" ;;
	*) return 1 ;;
	esac
	return 0
}

gh_pr_edit_safe() {
	local arg="" next=""
	local -a args=("$@")
	local i=0
	while [[ "$i" -lt "${#args[@]}" ]]; do
		arg="${args[$i]}"
		next="${args[$((i + 1))]:-}"
		case "$arg" in
		--body-file)
			FAKE_BODY=$(<"$next")
			printf 'edit-body\n' >>"$WRITES"
			if [[ "$MOVE_HEAD_ON_EDIT" -eq 1 ]]; then
				FAKE_HEAD="$OTHER_HEAD"
				MOVE_HEAD_ON_EDIT=0
			fi
			;;
		--remove-label)
			FAKE_LABELS=$(printf '%s' "$FAKE_LABELS" | tr ',' '\n' | grep -vx "$next" | paste -sd, -)
			printf 'remove-label %s\n' "$next" >>"$WRITES"
			if [[ "$MOVE_HEAD_ON_UNLABEL" -eq 1 ]]; then
				FAKE_HEAD="$OTHER_HEAD"
				MOVE_HEAD_ON_UNLABEL=0
			fi
			;;
		--add-label)
			FAKE_LABELS="${FAKE_LABELS:+${FAKE_LABELS},}${next}"
			FAKE_EVENTS=$(jq -cn --argjson a "$FAKE_EVENTS" --argjson b "$(label_event 2026-11-21T00:01:00Z)" '$a + $b')
			printf 'add-label %s\n' "$next" >>"$WRITES"
			;;
		esac
		i=$((i + 1))
	done
	return 0
}

gh_pr_comment() { printf 'comment\n' >>"$WRITES"; return 0; }
_merge_resolve_repo() { printf '%s\n' "${1:-owner/repo}"; return 0; }
_issue_pr_only_contract_state() {
	local issue="$1"
	local slug="$2"
	if [[ -n "$PR_ONLY_SLUG" ]]; then
		[[ "${slug}#${issue}" == "$PR_ONLY_SLUG" ]] && return 0
		return 1
	fi
	return "$PR_ONLY_RC"
}
_gh_current_user_allows_repo_write() {
	if [[ "$WRITE_OK" -eq 1 ]]; then
		AIDEVOPS_GH_WRITE_PERMISSION_USER="verifier"
		return 0
	fi
	AIDEVOPS_GH_WRITE_PERMISSION_REASON="insufficient-permission:read"
	return 1
}
_gh_actor_has_repo_write_authority() {
	printf '%s\n' "${3:-}" >>"$ASSOCIATIONS"
	case "$2" in
	trusted | verifier) return 0 ;;
	*) return 1 ;;
	esac
}

OUT="${TEST_ROOT}/out.log"
run_verify() {
	VR_RC=0
	cmd_verify_runtime "$@" >"$OUT" 2>&1 || VR_RC=$?
	[[ -z "${VR_TEST_DEBUG:-}" ]] || { printf -- '--- rc=%s\n' "$VR_RC"; cat "$OUT"; }
	return 0
}
no_writes() { [[ ! -s "$WRITES" ]]; }
body_level() { printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body | jq -r .level; }
body_evidence() { printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body | jq -r .evidence; }

gh_issue_comment() {
	[[ "$*" == "42 --repo owner/repo --body-file "* ]] || return 1
	printf 'issue\n' >>"$WRITES"
	[[ "$WRITE_OK" == 1 ]] || return 1
	ISSUE_HISTORY=$(jq -nc --rawfile body "$5" '[{user:{login:"trusted"},body:$body}]')
	return 0
}
handoff() {
	local WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG=owner/repo
	_worker_runtime_handoff 7 owner/repo 42 "${1:-runtime-pending}"
	return $?
}

reset_fixture
handoff && handoff && [[ "$(<"$WRITES")" == issue && "$ISSUE_HISTORY" == *"PR #7"* &&
	"$ISSUE_HISTORY" == *"${LOCAL_HEAD:0:12}"* && "$ISSUE_HISTORY" == *"Runtime Testing"* &&
	"$ISSUE_HISTORY" != *Stripe* && "$ISSUE_HISTORY" != *verify-runtime* ]]
check "Critical handoff posts once across continuations without leaking the reason or command" $?
ISSUE_HISTORY=${ISSUE_HISTORY/trusted/outsider}
handoff && [[ "$(<"$WRITES")" == $'issue\nissue' ]]
check "outsider marker cannot suppress a handoff" $?
reset_fixture
_worker_runtime_handoff 7 owner/repo 42 runtime-pending && handoff pr-only,runtime-pending && no_writes
check "no worker assignment or mixed publication scope skips the notice" $?
for scenario in drift closed fork unlinked cross unknown mixed contract verified high unreadable; do
	reset_fixture
	case "$scenario" in
	drift) DRIFT_AFTER_PROBE=1 ;;
	closed) ISSUE_STATE=closed ;;
	fork) FAKE_CROSS=true ;;
	unlinked) FAKE_CLOSING='[]' ;;
	cross) FAKE_CLOSING=${DEFAULT_CLOSING/\"repo\"/\"other\"} ;;
	unknown) FAKE_COMMENTS='[]' ;;
	mixed) FAKE_COMMENTS=$(marker trusted pr-only,runtime-pending) ;;
	contract) PR_ONLY_RC=0 ;;
	verified) FAKE_BODY=${PENDING_BODY/runtime-pending/runtime-verified} ;;
	high) FAKE_BODY=${PENDING_BODY/Critical/High} ;;
	unreadable) ISSUE_HISTORY='' ;;
	esac
	handoff >"$OUT" 2>&1 || true
	no_writes
	check "handoff skips $scenario" $?
done
reset_fixture
WRITE_OK=0
! handoff && [[ "$(<"$WRITES")" == issue && "$FAKE_LABELS" == hold-for-review ]]
check "failed advisory write reports once without touching the hold" $?

# --- Success: non-author verifier, runtime-only scope ---
reset_fixture
run_verify 7 owner/repo --testing "$EVIDENCE"
check "verifier route succeeds" "$VR_RC"
grep -q 'VERIFY_RUNTIME_HOLD=lifted' "$OUT"
check "runtime-only hold is lifted" $?
cond_rc=1
[[ ",${FAKE_LABELS}," != *",hold-for-review,"* ]] && cond_rc=0
check "hold-for-review label removed" "$cond_rc"
cond_rc=1
[[ "$(body_level)" == "runtime-verified" ]] && cond_rc=0
check "body level is runtime-verified" "$cond_rc"
cond_rc=1
[[ "$(body_evidence)" == "$FINAL_EVIDENCE" ]] && cond_rc=0
check "evidence binds head and verifier" "$cond_rc"
metadata=$(printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body)
_runtime_testing_merge_refusal "$metadata" >/dev/null
check "merge recheck accepts the rewritten body" $?
cond_rc=1
[[ "$(jq -r .risk <<<"$metadata")" == "Critical" && "$FAKE_BODY" == *"Resolves #42"* ]] && cond_rc=0
check "risk and closing keyword preserved" "$cond_rc"
grep -q '^comment$' "$WRITES"
check "audit comment posted" $?
! _runtime_testing_merge_refusal "$(printf '%s' "$PENDING_BODY" | _runtime_testing_metadata_from_body)" >/dev/null
check "merge still refuses the original runtime-pending body" $?

# --- Refusals before any write ---
refuses_without_write() {
	local name="$1"
	shift
	run_verify "$@"
	[[ "$VR_RC" -ne 0 ]] && no_writes
	check "$name" $?
	return 0
}
reset_fixture; WRITE_OK=0
refuses_without_write "caller without write permission refuses" 7 --testing "$EVIDENCE"
reset_fixture; FAKE_HEAD="$OTHER_HEAD"
refuses_without_write "head mismatch refuses" 7 --testing "$EVIDENCE"
reset_fixture; FAKE_CROSS="true"
refuses_without_write "fork head refuses" 7 --testing "$EVIDENCE"
reset_fixture; FAKE_STATE="CLOSED"
refuses_without_write "closed PR refuses" 7 --testing "$EVIDENCE"
reset_fixture
refuses_without_write "bare marker evidence refuses" 7 --testing "runtime-verified"
reset_fixture
refuses_without_write "empty evidence refuses" 7 --testing ""
reset_fixture
refuses_without_write "placeholder evidence refuses" 7 --testing "none"
reset_fixture
refuses_without_write "closing keyword in evidence refuses" 7 --testing "Exercised the CLI; fixes #99"
reset_fixture
refuses_without_write "Runtime Testing heading in evidence refuses" 7 --testing $'ok\n## Runtime Testing\nx'
reset_fixture
refuses_without_write "an option in the evidence slot refuses" 7 --testing --dry-run
reset_fixture; FAKE_BODY="$SELF_BODY"
refuses_without_write "body merge already accepts refuses" 7 --testing "$EVIDENCE"
reset_fixture; FAKE_BODY=$'## Runtime Testing\n\n- **Risk level:** Low\n- **Verification:** self-assessed — x\n\n'"$PENDING_BODY"
refuses_without_write "ambiguous multi-section body refuses" 7 --testing "$EVIDENCE"
reset_fixture
WORKER_ISSUE_NUMBER=42 refuses_without_write "worker session refuses" 7 --testing "$EVIDENCE"
reset_fixture
printf 'tracked\n' >"${REPO_DIR}/f.txt" && git add f.txt
refuses_without_write "uncommitted tracked change refuses" 7 --testing "$EVIDENCE"
git rm -q --cached f.txt && rm -f "${REPO_DIR}/f.txt"
reset_fixture; EDIT_AT_READ=2
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -ne 0 ]] && ! grep -q '^edit-body' "$WRITES" && ! grep -q '^remove-label' "$WRITES"
check "body edited after the read is not overwritten" $?

# --- Hold kept: evidence recorded, label untouched ---
hold_kept() {
	local name="$1"
	run_verify 7 --testing "$EVIDENCE"
	[[ "$VR_RC" -eq 0 && ",${FAKE_LABELS}," == *",hold-for-review,"* ]] &&
		grep -q 'VERIFY_RUNTIME_HOLD=keep' "$OUT" && ! grep -q '^remove-label' "$WRITES"
	check "$name" $?
	return 0
}
reset_fixture; FAKE_COMMENTS=$(marker trusted "pr-only,runtime-pending")
hold_kept "PR-only recorded scope keeps the hold"
cond_rc=1
[[ "$(body_level)" == "runtime-verified" ]] && cond_rc=0
check "kept hold still records the runtime evidence" "$cond_rc"
reset_fixture; FAKE_COMMENTS="[]"
hold_kept "unrecorded scope keeps the hold"
reset_fixture; FAKE_COMMENTS=$(marker stranger runtime-pending)
hold_kept "untrusted marker author keeps the hold"
reset_fixture; PR_ONLY_RC=0
hold_kept "live PR-only contract keeps the hold"
reset_fixture; PR_ONLY_RC=2
hold_kept "unverifiable PR-only contract keeps the hold"
reset_fixture
FAKE_CLOSING='[{"number":42,"repository":{"owner":{"login":"owner"},"name":"repo"}},{"number":5,"repository":{"owner":{"login":"other"},"name":"tasks"}}]'
PR_ONLY_SLUG="other/tasks#5"
hold_kept "PR-only contract in another repository keeps the hold"
reset_fixture
quoted=$(jq -cn '[{created_at:"2026-11-21T00:00:09Z", author_association:"OWNER", user:{login:"trusted"},
	body:"<!-- MERGE_SUMMARY -->\nSummary quotes <!-- aidevops:hold-scope scopes=runtime-pending --> inline"}]')
FAKE_COMMENTS=$(jq -cn --argjson a "$(marker trusted "pr-only,runtime-pending")" --argjson b "$quoted" '$a + $b')
hold_kept "a marker quoted in a newer comment is not a scope record"
reset_fixture
FAKE_EVENTS=$(jq -cn --argjson a "$(label_event "$LABELED_AT")" --argjson b "$(label_event 2026-11-21T00:00:30Z)" '$a + $b')
hold_kept "a record from an earlier hold does not lift a later manual hold"
reset_fixture; FAKE_COMMENTS=$(marker trusted runtime-pending MEMBER)
run_verify 7 --testing "$EVIDENCE"
grep -qx 'CONTRIBUTOR' "$ASSOCIATIONS" && ! grep -qx 'MEMBER' "$ASSOCIATIONS" && grep -q 'VERIFY_RUNTIME_HOLD=lifted' "$OUT"
check "a MEMBER record author is confirmed by repository permission" $?

# --- Repairable verified and self-assessed bodies ---
reset_fixture
FAKE_BODY=$(printf '%s' "$PENDING_BODY" | VR_EVIDENCE="Ran it (verified at head ${OTHER_HEAD:0:12} by @someone)" \
	VR_FROM_LEVEL=runtime-pending _verify_runtime_rewrite_body)
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -eq 0 && "$(body_evidence)" == "$FINAL_EVIDENCE" ]] && grep -q '^edit-body' "$WRITES"
check "evidence for another head is re-recorded, not reused" $?
reset_fixture; FAKE_BODY="$SELF_CRITICAL_BODY"; FAKE_LABELS=""
! _runtime_testing_merge_refusal "$(printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body)" >/dev/null
check "merge refuses a hand-edited Critical self-assessed body" $?
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -eq 0 && "$(body_level)" == "runtime-verified" ]] && grep -q 'VERIFY_RUNTIME_HOLD=absent' "$OUT"
check "a Critical self-assessed body refused at merge is verified" $?
reset_fixture; FAKE_LABELS=""
FAKE_BODY=$(printf '%s' "$PENDING_BODY" |
	awk '/^- \*\*Verification:\*\* runtime-pending —/ {print "- **Verification:**"; print "  - nested evidence bullet"; next} {print}')
! _runtime_testing_merge_refusal "$(printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body)" >/dev/null
check "merge refuses a Verification line with no level (GH#39918)" $?
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -eq 0 && "$(body_level)" == "runtime-verified" && "$(body_evidence)" == "$FINAL_EVIDENCE" ]] && grep -q '^edit-body' "$WRITES"
check "a Verification line with no level and nested bullets is rewritten (GH#39918)" $?
reset_fixture; FAKE_LABELS=""
FAKE_BODY=$(printf '%s' "$PENDING_BODY" | sed 's/^- \*\*Verification:\*\* runtime-pending — /- **Verification:** runtime-pending: /')
cond_rc=1
[[ "$(body_level)" == "runtime-pending" ]] && cond_rc=0
check "a colon-separated runtime-pending line parses its level (GH#40736)" "$cond_rc"
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -eq 0 && "$(body_level)" == "runtime-verified" && "$(body_evidence)" == "$FINAL_EVIDENCE" ]] && grep -q '^edit-body' "$WRITES"
check "a colon-separated runtime-pending line is rewritten (GH#40736)" $?

# --- Dry run, idempotent rerun, head races ---
reset_fixture
run_verify 7 --testing "$EVIDENCE" --dry-run
[[ "$VR_RC" -eq 0 ]] && no_writes && grep -q '+ - \*\*Verification:\*\* runtime-verified' "$OUT"
check "dry run previews without writing" $?

reset_fixture
run_verify 7 --testing "$EVIDENCE"
: >"$WRITES"
FAKE_LABELS="hold-for-review"
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -eq 0 ]] && ! grep -q '^edit-body' "$WRITES" && grep -q '^remove-label' "$WRITES"
check "rerun on a verified body retries only the label" $?

reset_fixture; MOVE_HEAD_ON_EDIT=1
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -ne 0 && "$FAKE_BODY" == "$PENDING_BODY" ]] && ! grep -q '^remove-label' "$WRITES"
check "head moved during edit restores the pending body" $?

reset_fixture; MOVE_HEAD_ON_UNLABEL=1
run_verify 7 --testing "$EVIDENCE"
[[ "$VR_RC" -ne 0 && ",${FAKE_LABELS}," == *",hold-for-review,"* ]] &&
	grep -q '^add-label hold-for-review' "$WRITES" && [[ "$(tail -n 1 "$WRITES")" == "comment" ]]
check "head moved at label removal reapplies and re-records the hold" $?

# --- Hold-scope marker recording ---
reset_fixture; FAKE_COMMENTS=$(marker trusted runtime-pending)
_record_hold_scope_marker 7 owner/repo runtime-pending && no_writes
check "matching trusted marker is not reposted" $?
reset_fixture
FAKE_EVENTS=$(jq -cn --argjson a "$(label_event "$LABELED_AT")" --argjson b "$(label_event 2026-11-21T00:00:30Z)" '$a + $b')
_record_hold_scope_marker 7 owner/repo runtime-pending && grep -q '^comment$' "$WRITES"
check "a re-applied hold gets a fresh scope record" $?
reset_fixture; FAKE_COMMENTS="[]"
_record_hold_scope_marker 7 owner/repo "pr-only,runtime-pending" && grep -q '^comment$' "$WRITES"
check "new scope posts a marker" $?
! _record_hold_scope_marker 7 owner/repo 'bad scope'
check "malformed scope tokens are rejected" $?

# --- Legacy Low/Medium completion: no interactive runtime attestation ---
reset_fixture; FAKE_BODY="$SELF_BODY"
notice=$(cmd_runtime_pending_notice 7 owner/repo)
printf '%s' "$notice" | jq -e '.risk == "Low" and .level == "self-assessed"' >/dev/null
check "notice exposes parsed Low completed metadata" $?
no_writes
check "default notice remains read-only" $?
cmd_runtime_pending_notice 7 owner/repo --lift-completed >"$OUT" 2>&1
check "Low completed hold lifts" $?
[[ "$FAKE_LABELS" == "" && "$(body_level)" == self-assessed ]] && grep -q '^comment' "$WRITES"
check "legacy lift audits without claiming runtime verification" $?
for legacy_case in pending high pr-only unrecorded permission race fork no-takeover closed; do
	reset_fixture; FAKE_BODY="$SELF_BODY"
	case "$legacy_case" in
	pending) FAKE_BODY="$PENDING_BODY" ;;
	high) FAKE_BODY="$SELF_CRITICAL_BODY" ;;
	pr-only) PR_ONLY_RC=0 ;;
	unrecorded) FAKE_COMMENTS='[]' ;;
	permission) WRITE_OK=0 ;;
	race) PENDING_AT_READ=2 ;;
	fork) FAKE_CROSS=true ;;
	no-takeover) FAKE_LABELS='hold-for-review,no-takeover' ;;
	closed) FAKE_STATE=CLOSED ;;
	esac
	! cmd_runtime_pending_notice 7 owner/repo --lift-completed >"$OUT" 2>&1 &&
		! grep -q '^remove-label' "$WRITES"
	check "legacy lift refuses ${legacy_case}" $?
done
reset_fixture; FAKE_BODY="$SELF_BODY"; MOVE_HEAD_ON_UNLABEL=1
! cmd_runtime_pending_notice 7 owner/repo --lift-completed >"$OUT" 2>&1 &&
	[[ ",${FAKE_LABELS}," == *",hold-for-review,"* ]]
check "legacy head race reapplies hold" $?

# GH#41460: stale Critical is reclassified only from a complete Low path set.
KEYWORD_FILES='["context/keywords.md","context/keywords/entities.toon","context/keywords/queries.toon","context/keywords/targets.toon"]'
reset_fixture; FAKE_COMPARE_FILES="$KEYWORD_FILES"
cmd_runtime_pending_notice 7 owner/repo --rederive-low >"$OUT" 2>&1 &&
	[[ "$(body_level)" == self-assessed && "$(body_evidence)" == "$pending_reason" &&
		",${FAKE_LABELS}," != *",hold-for-review,"* ]] &&
	[[ "$(printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body | jq -r .risk)" == Low ]] &&
	grep -q '^comment' "$WRITES"
check "stale Critical keyword-only hold re-derives Low with original evidence and audit" $?
for low_case in runtime rename empty truncated fork person pr-only permission body-race head-edit head-unlabel; do
	reset_fixture; FAKE_COMPARE_FILES="$KEYWORD_FILES"
	case "$low_case" in
	runtime) FAKE_COMPARE_FILES='["src/auth.sh"]' ;;
	rename) FAKE_COMPARE_FILES='[{"filename":"context/keywords/targets.toon","previous_filename":"src/auth.sh"}]' ;;
	empty) FAKE_COMPARE_FILES='[]' ;;
	truncated) FAKE_COMPARE_FILES=$(jq -nc '[range(300) | "README.md"]') ;;
	fork) FAKE_CROSS=true ;;
	person) FAKE_LABELS='hold-for-review,no-takeover' ;;
	pr-only) PR_ONLY_RC=0 ;;
	permission) WRITE_OK=0 ;;
	body-race) EDIT_AT_READ=2 ;;
	head-edit) MOVE_HEAD_ON_EDIT=1 ;;
	head-unlabel) MOVE_HEAD_ON_UNLABEL=1 ;;
	esac
	! cmd_runtime_pending_notice 7 owner/repo --rederive-low >"$OUT" 2>&1 &&
		[[ ",${FAKE_LABELS}," == *",hold-for-review,"* ]]
	check "Low re-derivation retains hold for ${low_case}" $?
done

# --- GH#40607: headless runtime-verify-high verifier and --decline ---
HIGH_BODY=$(runtime_verifier=worker-eligible _build_pr_body "42" "Pulse route" "needs a local run" "src/pulse.sh" \
	"<!-- aidevops:sig -->" "Resolves" "High" "runtime-pending")
HIGH_INTERACTIVE_BODY=$(_build_pr_body "42" "Pulse route" "needs a local run" "src/pulse.sh" \
	"<!-- aidevops:sig -->" "Resolves" "High" "runtime-pending")
body_verifier() { printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body | jq -r .verifier; }
# Pulse's lease root resolves from the passwd home; point it at the fixture.
LEASE_ROOT="${TEST_ROOT}/ci-pr-repair"
_verify_runtime_dispatch_state_root() { printf '%s\n' "$LEASE_ROOT"; return 0; }
REPO_HASH=$(_verify_runtime_sha256 owner/repo)
HIGH_KIND_HASH=$(_verify_runtime_sha256 runtime-verify-high)
SESSION_KEY="ci-repair-${REPO_HASH}-7-${LOCAL_HEAD:0:12}"
# Write the lease Pulse records for a dispatched session. Args: pid [status]
# [fingerprint] [session] [pid_start].
write_lease() {
	local pid="$1"
	local status="${2:-dispatched}"
	local fingerprint="${3:-$HIGH_KIND_HASH}"
	local session="${4:-$SESSION_KEY}"
	local pid_start="${5:-$(ps -p "$pid" -o lstart= 2>/dev/null)}"
	local lease_dir="${LEASE_ROOT}/${REPO_HASH}-7-${LOCAL_HEAD}"
	rm -rf "$LEASE_ROOT"
	mkdir -p "$lease_dir" || return 1
	jq -n --arg head "$LOCAL_HEAD" --arg fingerprint "$fingerprint" --argjson pid "$pid" \
		--arg pid_start "$pid_start" --arg status "$status" --arg session "$session" \
		'{repo:"owner/repo", pr:7, head:$head, fingerprint:$fingerprint, pid:$pid,
		pid_start:$pid_start, status:$status, session:$session}' >"${lease_dir}/state.json"
	return $?
}
reset_headless() {
	reset_fixture
	FAKE_BODY="$HIGH_BODY"
	FAKE_LABELS="origin:worker,hold-for-review"
	FAKE_COMPARE_FILES='["src/pulse.sh"]'
	HL_KIND=runtime-verify-high HL_PR=7 HL_HEAD="$LOCAL_HEAD" HL_DISPATCH="$SESSION_KEY" HL_ACTIONS=""
	HL_WORKER_REPO=owner/repo
	# The leased session is this test process, an ancestor of every call.
	write_lease "$$"
	return 0
}
headless_verify() {
	HEADLESS=true WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG="$HL_WORKER_REPO" GITHUB_ACTIONS="$HL_ACTIONS" \
		AIDEVOPS_RUNTIME_VERIFY_KIND="$HL_KIND" AIDEVOPS_PR_REPAIR_NUMBER="$HL_PR" \
		AIDEVOPS_PR_REPAIR_HEAD_SHA="$HL_HEAD" AIDEVOPS_RUNTIME_VERIFY_DISPATCH="$HL_DISPATCH" \
		run_verify "$@"
	return 0
}
headless_refuses() {
	local name="$1"
	shift
	headless_verify "$@"
	[[ "$VR_RC" -ne 0 ]] && no_writes
	check "$name" $?
	return 0
}
cond_rc=1
[[ "$(printf '%s' "$HIGH_BODY" | _runtime_testing_metadata_from_body | jq -r .verifier)" == worker-eligible &&
	"$(printf '%s' "$HIGH_INTERACTIVE_BODY" | _runtime_testing_metadata_from_body | jq -r .verifier)" == interactive ]] && cond_rc=0
check "generated bodies record the explicit verifier, interactive by default" "$cond_rc"
! runtime_verifier=worker-eligible _build_pr_body "42" "x" "y" "z" "<!-- aidevops:sig -->" "Resolves" "Critical" "runtime-pending" >/dev/null 2>&1
check "Critical cannot be generated worker-eligible" $?
reset_headless
headless_verify 7 owner/repo --testing "$EVIDENCE"
[[ "$VR_RC" -eq 0 && "$(body_level)" == runtime-verified && ",${FAKE_LABELS}," != *",hold-for-review,"* ]] &&
	grep -q 'VERIFY_RUNTIME_HOLD=lifted' "$OUT" && [[ "$(body_evidence)" == *"runtime-verify-high dispatch ${HL_DISPATCH}; PR author @worker-bot"* ]]
check "headless verifier records dispatch-bound evidence and lifts the hold" $?
reset_headless; FAKE_BODY="$PENDING_BODY"
headless_refuses "headless verifier refuses Critical" 7 owner/repo --testing "$EVIDENCE"
reset_headless; FAKE_BODY="$HIGH_INTERACTIVE_BODY"
headless_refuses "headless verifier refuses an interactive classification" 7 owner/repo --testing "$EVIDENCE"
reset_headless; HL_KIND=""
headless_refuses "headless caller without the dispatch kind refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; HL_PR=8
headless_refuses "headless dispatch for another PR refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; HL_DISPATCH='bad id'
headless_refuses "malformed dispatch id refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; HL_ACTIONS=true
headless_refuses "CI is never a verifier" 7 owner/repo --testing "$EVIDENCE"
reset_headless; FAKE_HEAD="$OTHER_HEAD"
headless_refuses "PR head other than the dispatched head refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; HL_HEAD="$OTHER_HEAD"
headless_refuses "dispatch for a head with no lease refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; FAKE_LABELS="hold-for-review"
headless_refuses "PR without worker origin refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; FAKE_LABELS="origin:worker,hold-for-review,needs-maintainer-review"
headless_refuses "person-owned PR refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; FAKE_COMMENTS="[]"
headless_refuses "non-liftable hold refuses with nothing written" 7 owner/repo --testing "$EVIDENCE"
reset_headless; WRITE_OK=0
headless_refuses "headless caller without write permission refuses" 7 owner/repo --testing "$EVIDENCE"
# The dispatch environment only names a lease; the Pulse-written lease decides.
reset_headless; rm -rf "$LEASE_ROOT"
headless_refuses "headless caller without a Pulse lease refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; rm -rf "$LEASE_ROOT"
headless_refuses "headless caller without a Pulse lease cannot decline" 7 owner/repo --decline --testing "Tried it"
reset_headless; HL_DISPATCH="ci-repair-abc-7-${LOCAL_HEAD:0:12}"
headless_refuses "dispatch id that does not name this repository refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; write_lease "$$" dispatched "$(_verify_runtime_sha256 ci-failure)"
headless_refuses "CI-repair lease is not a verifier lease" 7 owner/repo --testing "$EVIDENCE"
reset_headless; write_lease "$$" preparing
headless_refuses "lease that is not dispatched refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; write_lease "$$" dispatched "$HIGH_KIND_HASH" "ci-repair-other"
headless_refuses "lease for another session refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless; write_lease "$$" dispatched "$HIGH_KIND_HASH" "$SESSION_KEY" "Thu Jan  1 00:00:00 1970"
headless_refuses "lease whose session is no longer live refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless
sleep 30 &
sibling_pid=$!
write_lease "$sibling_pid"
headless_refuses "process outside the leased session refuses" 7 owner/repo --testing "$EVIDENCE"
kill "$sibling_pid" 2>/dev/null
wait "$sibling_pid" 2>/dev/null
reset_headless; HL_WORKER_REPO=owner/other
headless_refuses "worker dispatched for another repository refuses" 7 owner/repo --testing "$EVIDENCE"
reset_headless
headless_refuses "target repository other than the dispatched one refuses" 7 owner/other --testing "$EVIDENCE"
# Risk is re-derived from the files at the dispatched head, not the body.
reset_headless; FAKE_COMPARE_FILES='["src/pulse.sh","src/auth.sh"]'
headless_verify 7 owner/repo --testing "$EVIDENCE"
[[ "$VR_RC" -ne 0 ]] && no_writes && grep -q "re-derives to risk 'Critical'" "$OUT"
check "files at the head that derive Critical refuse" $?
reset_headless; FAKE_COMPARE_FILES='[]'
headless_verify 7 owner/repo --testing "$EVIDENCE"
[[ "$VR_RC" -ne 0 ]] && no_writes && grep -q 'Could not re-derive' "$OUT"
check "head whose files cannot be re-derived refuses" $?
reset_headless; FAKE_COMPARE_FILES='["src/auth.sh"]'
headless_verify 7 owner/repo --decline --testing "The head now touches auth; a person verifies it"
[[ "$VR_RC" -eq 0 && "$(body_verifier)" == interactive ]] && ! grep -q '^remove-label' "$WRITES"
check "a Critical head can still be declined to a person" $?
reset_headless
headless_verify 7 owner/repo --decline --testing "Tried the suite; it needs a hardware token" --dry-run
[[ "$VR_RC" -eq 0 ]] && no_writes
check "decline dry run writes nothing" $?
reset_headless
headless_verify 7 owner/repo --decline --testing "Tried the suite; it needs a hardware token"
[[ "$VR_RC" -eq 0 && "$(body_verifier)" == interactive && "$(body_level)" == runtime-pending ]] &&
	[[ ",${FAKE_LABELS}," == *",hold-for-review,"* ]] && ! grep -q '^remove-label' "$WRITES" &&
	grep -q '^comment$' "$WRITES" && grep -q 'VERIFY_RUNTIME_HOLD=keep' "$OUT"
check "decline reclassifies interactive, keeps the hold and records the attempt" $?
metadata=$(printf '%s' "$FAKE_BODY" | _runtime_testing_metadata_from_body)
cond_rc=1
[[ "$(jq -r .risk <<<"$metadata")" == High && "$(jq -r .sections <<<"$metadata")" == 1 && "$FAKE_BODY" == *"needs a hardware token"* ]] && cond_rc=0
check "declined body keeps risk and one Runtime Testing section" "$cond_rc"
: >"$WRITES"
headless_refuses "a declined PR is no longer headlessly verifiable" 7 owner/repo --testing "$EVIDENCE"
reset_headless; FAKE_BODY="$HIGH_INTERACTIVE_BODY"
run_verify 7 owner/repo --decline --testing "Tried it locally"
[[ "$VR_RC" -eq 0 ]] && no_writes
check "interactive decline of an already-interactive PR writes nothing" $?
reset_headless; EDIT_AT_READ=2
headless_verify 7 owner/repo --decline --testing "Tried the suite; it needs a hardware token"
[[ "$VR_RC" -ne 0 ]] && no_writes
check "decline never overwrites a body edited after the read" $?

# The leased local repair branch must regenerate the original PR, never a new
# repair-branch PR or a force push. GitHub and transport remain controlled stubs.
reset_fixture; FAKE_BODY="$SELF_BODY"; FAKE_LABELS='origin:worker,hold-for-review'
AIDEVOPS_PR_REPAIR_NUMBER=7
AIDEVOPS_PR_REPAIR_HEAD_REF=feature/original
AIDEVOPS_PR_REPAIR_HEAD_SHA="$LOCAL_HEAD"
skip_rebase=1
target=$(_runtime_completion_target_branch owner/repo repair/test)
[[ "$target" == feature/original ]]
check "completion maps repair checkout to original PR branch" $?
FAKE_HEAD="$OTHER_HEAD"
! _runtime_completion_target_branch owner/repo repair/test >/dev/null
check "completion target rejects a moved head" $?
FAKE_HEAD="$LOCAL_HEAD"; skip_rebase=0
! _runtime_completion_target_branch owner/repo repair/test >/dev/null
check "completion target requires no-rebase" $?
skip_rebase=1; FAKE_LABELS='origin:worker,hold-for-review,no-takeover'
! _runtime_completion_target_branch owner/repo repair/test >/dev/null
check "completion target preserves no-takeover" $?

reset_fixture; FAKE_BODY="$SELF_BODY"; FAKE_LABELS='origin:worker,hold-for-review'
AIDEVOPS_RUNTIME_PENDING_COMPLETION=1
REMOTE_CLASS=fast-forward
_classify_remote_branch() { printf '%s %s\n' "$REMOTE_CLASS" "$LOCAL_HEAD"; return 0; }
timeout() { shift; "$@"; return $?; }
git() {
	local action="${1:-}"
	if [[ "$action" == push ]]; then
		printf '%s\n' "$*" >>"$WRITES"
		return 0
	fi
	if [[ "$action" == branch && "${2:-}" == --show-current ]]; then
		printf 'repair/test\n'
		return 0
	fi
	"$TEST_NATIVE_GIT" "$@"
	return $?
}
: >"$WRITES"
_push_branch feature/original 0 owner/repo
grep -qxF "push -u origin ${LOCAL_HEAD}:refs/heads/feature/original" "$WRITES"
check "completion uses an ordinary push of the ancestry-proven head to the original branch" $?
FAKE_LABELS='origin:worker,hold-for-review,no-takeover'
: >"$WRITES"
! _push_branch feature/original 0 owner/repo && no_writes
check "prepush refresh preserves newly protected ownership" $?
! _create_or_continue_pr '' owner/repo title body origin:worker >/dev/null
check "completion publication cannot create a replacement PR" $?
! _create_or_continue_pr 8 owner/repo title body origin:worker >/dev/null
check "completion publication binds the dispatched PR number" $?
for REMOTE_CLASS in foreign own-rewrite absent unknown; do
	: >"$WRITES"
	! _push_branch feature/original 0 owner/repo && no_writes
	check "completion refuses ${REMOTE_CLASS} without a replacement branch" $?
done

printf '\n%d tests run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
