#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Stub case for pulse-merge-runtime-pending-notice.sh (GH#39645): a liftable
# hold notifies once per head, a repeat at the same head and a non-liftable hold
# notify nobody, a new head notifies again, no live session (including after a
# notified session exits) logs ATTENTION, and a head with pending or red
# required checks waits until they are green. A red head of a worker or
# takeover PR routes to CI repair (t19244); other owners and holds do not.
set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${TEST_DIR}/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
check() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s: expected [%s] got [%s]\n' "$name" "$expected" "$actual"
		FAILURES=$((FAILURES + 1))
	fi
	return 0
}

HEAD_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
HEAD_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

cat >"${WORK}/helper.sh" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == "runtime-pending-notice" ]] || exit 2
[[ "$(cat "$STUB_DIR/decision")" == "lift" ]] || exit 1
if [[ "${4:-}" == --lift-completed ]]; then
	printf 'lift\n' >>"$STUB_DIR/lifts"
	exit 0
fi
if [[ "${4:-}" == --rederive-low ]]; then
	[[ "${STUB_REDERIVE_LOW:-0}" == 1 ]] || exit 1
	printf 'rederived\n' >>"$STUB_DIR/rederived"
	exit 0
fi
jq -nc --argjson pr "$2" --arg repo "$3" --arg head "$(cat "$STUB_DIR/head")" \
	--arg risk "${STUB_RISK:-High}" --arg level "${STUB_LEVEL:-runtime-pending}" --arg verifier "${STUB_VERIFIER:-}" \
	'{pr: $pr, repo: $repo, head: $head, risk:$risk, level:$level, verifier:$verifier, held_since: "2026-11-21T05:00:00Z", reason: "no device available", command: "full-loop-helper.sh verify-runtime \($pr) \($repo) --testing \"<evidence>\""}'
EOF
# Like the real CLI, send opens --text-file as a path ("-" is not stdin).
cat >"${WORK}/bus.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
list) cat "$STUB_DIR/sessions" ;;
send)
	session="$2" text_file=""
	shift 2
	while [[ $# -gt 0 ]]; do
		[[ "$1" == "--text-file" ]] && text_file="${2:-}"
		shift
	done
	[[ -f "$text_file" ]] || exit 1
	printf '%s\n' "$session" >>"$STUB_DIR/sent"
	cat "$text_file" >>"$STUB_DIR/sent-text"
	;;
esac
EOF
chmod +x "${WORK}/helper.sh" "${WORK}/bus.sh"

export STUB_DIR="${WORK}/stub"
mkdir -p "$STUB_DIR"
export LOGFILE="${WORK}/pulse.log"
export PULSE_RUNTIME_PENDING_NOTICE_STATE_DIR="${WORK}/state"
export PULSE_RUNTIME_PENDING_FULL_LOOP_HELPER="${WORK}/helper.sh"
export PULSE_RUNTIME_PENDING_SESSION_BUS_HELPER="${WORK}/bus.sh"
export PULSE_RUNTIME_PENDING_RECHECK_SECONDS=0
export PULSE_RUNTIME_PENDING_RECHECK_SENT_SECONDS=0
: >"$LOGFILE"

# shellcheck source=../pulse-merge-runtime-pending-notice.sh
source "${SCRIPTS_DIR}/pulse-merge-runtime-pending-notice.sh"

sent_count() {
	[[ -f "${STUB_DIR}/sent" ]] || { printf '0\n'; return 0; }
	wc -l <"${STUB_DIR}/sent" | tr -d ' '
	return 0
}

printf 'lift\n' >"${STUB_DIR}/decision"
printf '%s\n' "$HEAD_A" >"${STUB_DIR}/head"
printf '%s\n' '[{"session_id":"ses_tui1","kind":"tui","messageable":true,"repo":"o/r"},{"session_id":"ses_w1","kind":"headless","messageable":true,"repo":"o/r"},{"session_id":"ses_other","kind":"tui","messageable":true,"repo":"o/x"}]' >"${STUB_DIR}/sessions"

_pmrp_route_held_pr 7 o/r
check "lift sends one notice to the interactive session on the repo" "1" "$(sent_count)"
check "notice targets the interactive session only" "ses_tui1" "$(<"${STUB_DIR}/sent")"
check "notice carries the head and command" "2" "$(grep -cE -e "${HEAD_A}|verify-runtime 7 o/r --testing" "${STUB_DIR}/sent-text")"
check "notice keeps the recorded reason intact" "1" "$(grep -cF -e 'data only): no device available' "${STUB_DIR}/sent-text")"

# A successful guarded reclassification stops before verifier notification.
STUB_RISK=Critical STUB_REDERIVE_LOW=1 _pmrp_route_held_pr 70 o/r
check "stale Critical asks helper to re-derive Low" "rederived" "$(<"${STUB_DIR}/rederived")"
check "re-derived Low sends no interactive notice" "1" "$(sent_count)"

_pmrp_route_held_pr 7 o/r
check "repeat cycle at the same head sends nothing" "1" "$(sent_count)"

printf '%s\n' "$HEAD_B" >"${STUB_DIR}/head"
_pmrp_route_held_pr 7 o/r
check "a new head sends one more notice" "2" "$(sent_count)"

printf 'keep\n' >"${STUB_DIR}/decision"
_pmrp_route_held_pr 8 o/r
check "keep decision sends nothing" "2" "$(sent_count)"

printf 'lift\n' >"${STUB_DIR}/decision"
printf '[]\n' >"${STUB_DIR}/sessions"
_pmrp_route_held_pr 9 o/r
check "no live session sends nothing" "2" "$(sent_count)"
check "no live session logs one ATTENTION line with age" "1" "$(grep -cE -e 'ATTENTION: PR #9 in o/r is held as runtime-pending \(held [0-9]+ min\)' "$LOGFILE")"
check "ATTENTION line keeps the recorded reason intact" "1" "$(grep -cF -e 'reason: no device available (GH#39645)' "$LOGFILE")"

printf '%s\n' '[{"session_id":"ses_tui1","kind":"tui","messageable":true,"repo":"o/r"}]' >"${STUB_DIR}/sessions"
_pmrp_route_held_pr 9 o/r
check "a session appearing later receives the notice" "3" "$(sent_count)"

printf '[]\n' >"${STUB_DIR}/sessions"
_pmrp_route_held_pr 9 o/r
check "a notified session leaving sends nothing more" "3" "$(sent_count)"
check "a notified session leaving logs ATTENTION again" "2" "$(grep -cE -e 'ATTENTION: PR #9 in o/r' "$LOGFILE")"
printf '%s\n' '[{"session_id":"ses_tui1","kind":"tui","messageable":true,"repo":"o/r"}]' >"${STUB_DIR}/sessions"

# With the merge pass's required-check helpers sourced, a head whose required
# checks are pending or red is never offered to a verifier; a green head is.
# One exact-head rollup per read: the state file picks which one.
_required_contexts_for_default_branch() {
	printf 'Framework Validation\nLint\n'
	return 0
}
gh_pr_check_runs_rest() {
	local fv="success" lint='"completed","conclusion":"success"'
	case "$(<"${STUB_DIR}/ci")" in
	pending) fv="" ;;
	red) fv="failure" ;;
	mixed) fv="failure" lint='"in_progress","conclusion":null' ;;
	downstream)
		# GH#40403: Lint depends on the failed job, so it is skipped under
		# another name and the required Lint context never reports.
		# shellcheck disable=SC2016 # Literal unexpanded GitHub matrix name.
		printf '%s\n' '[{"name":"Framework Validation","status":"completed","conclusion":"failure"},{"name":"Lint (${{ matrix.php }})","status":"completed","conclusion":"skipped"}]'
		return 0
		;;
	esac
	printf '[{"name":"Framework Validation","status":"completed","conclusion":%s},{"name":"Lint","status":%s}]\n' \
		"$([[ -n "$fv" ]] && printf '"%s"' "$fv" || printf 'null')" "$lint"
	return 0
}
# t19244: a red head routes to CI repair through the real finalizer label gate;
# the fix-worker route itself is stubbed and records its arguments.
# shellcheck source=../pulse-merge-feedback-finalizer.sh
source "${SCRIPTS_DIR}/pulse-merge-feedback-finalizer.sh"
_route_pr_to_fix_worker() {
	local rc=0
	printf '%s|%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" "${8:-}" >>"${STUB_DIR}/routes"
	[[ -f "${STUB_DIR}/route_rc" ]] && rc=$(<"${STUB_DIR}/route_rc")
	return "$rc"
}
route_count() {
	[[ -f "${STUB_DIR}/routes" ]] || { printf '0\n'; return 0; }
	wc -l <"${STUB_DIR}/routes" | tr -d ' '
	return 0
}
WORKER_LABELS="origin:worker,hold-for-review,status:in-review"

printf 'pending\n' >"${STUB_DIR}/ci"
_pmrp_route_held_pr 10 o/r 77 "$WORKER_LABELS"
check "pending required checks send nothing" "3" "$(sent_count)"
check "pending required checks route no CI repair" "0" "$(route_count)"
printf 'mixed\n' >"${STUB_DIR}/ci"
_pmrp_route_held_pr 10 o/r 77 "$WORKER_LABELS"
check "a failure beside an active required check sends nothing" "3" "$(sent_count)"
check "a failure beside an active required check routes no CI repair" "0" "$(route_count)"
printf 'red\n' >"${STUB_DIR}/ci"
_pmrp_route_held_pr 10 o/r 77 "$WORKER_LABELS"
check "red required checks send nothing" "3" "$(sent_count)"
check "red required checks log the failing context" "1" "$(grep -cE -e 'notice for o/r#10@b{12} deferred: required checks failing \(Framework Validation\)' "$LOGFILE")"
check "red worker PR routes one CI repair for its head" "1" "$(route_count)"
check "CI repair route gets the PR, issue, kind, labels and head" "10|o/r|77|ci|${WORKER_LABELS}|${HEAD_B}" "$(<"${STUB_DIR}/routes")"
check "CI repair route logs that the hold is kept" "1" "$(grep -cF -e 'o/r#10@bbbbbbbbbbbb has failing required checks; CI repair route rc=0; hold-for-review kept (t19244)' "$LOGFILE")"
printf 'green\n' >"${STUB_DIR}/ci"
_pmrp_route_held_pr 10 o/r 77 "$WORKER_LABELS"
check "green required checks send the notice" "4" "$(sent_count)"
check "green required checks route no CI repair" "1" "$(route_count)"
# A notified head whose same-SHA CI re-run turns red still routes repair.
printf 'red\n' >"${STUB_DIR}/ci"
_pmrp_route_held_pr 10 o/r 77 "$WORKER_LABELS"
check "a notified head that turns red sends nothing more" "4" "$(sent_count)"
check "a notified head that turns red routes CI repair" "2" "$(route_count)"

_pmrp_route_held_pr 11 o/r 77 "origin:interactive,origin:worker-takeover,hold-for-review"
check "red worker-takeover PR routes CI repair" "3" "$(route_count)"
for refused in "origin:interactive,hold-for-review" "origin:worker,hold-for-review,external-contributor" \
	"origin:worker,hold-for-review,no-takeover" "origin:worker,hold-for-review,needs-maintainer-review" \
	"hold-for-review" ""; do
	_pmrp_route_held_pr 12 o/r 77 "$refused"
	check "red PR labelled [${refused}] routes no CI repair" "3" "$(route_count)"
done
printf 'keep\n' >"${STUB_DIR}/decision"
_pmrp_route_held_pr 13 o/r 77 "$WORKER_LABELS"
check "red PR whose hold is not runtime-pending-only routes no CI repair" "3" "$(route_count)"
printf 'lift\n' >"${STUB_DIR}/decision"
check "a dispatched CI repair logs no ATTENTION" "0" "$(grep -cF -e 'CI repair could not proceed' "$LOGFILE")"
printf '75\n' >"${STUB_DIR}/route_rc"
_pmrp_route_held_pr 14 o/r 77 "$WORKER_LABELS"
check "a deferred CI repair route logs ATTENTION with its rc" "1" "$(grep -cF -e 'ATTENTION: PR #14 in o/r is held as runtime-pending with failing required checks and CI repair could not proceed (route rc=75;' "$LOGFILE")"
rm -f "${STUB_DIR}/route_rc"

# GH#40403: an absent required context (a downstream job skipped because the
# failed job blocks it) must not mask the terminal failure as pending.
printf 'downstream\n' >"${STUB_DIR}/ci"
before_routes=$(route_count)
_pmrp_route_held_pr 20 o/r 77 "$WORKER_LABELS"
check "a failure beside an absent required context logs the failing context" "1" "$(grep -cE -e 'notice for o/r#20@b{12} deferred: required checks failing \(Framework Validation\)' "$LOGFILE")"
check "a failure beside an absent required context routes CI repair" "$((before_routes + 1))" "$(route_count)"
check "a failure beside an absent required context sends nothing" "4" "$(sent_count)"

# Legacy completion uses the same origin boundary but never notifies a verifier.
printf 'green\n' >"${STUB_DIR}/ci"
export STUB_RISK=Low STUB_LEVEL=runtime-pending
before_routes=$(route_count)
_pmrp_route_held_pr 15 o/r 77 "$WORKER_LABELS"
check "Low pending routes completion" "$((before_routes + 1))" "$(route_count)"
check "Low completion sends no interactive notice" "4" "$(sent_count)"
check "completion kind and head reach the shared dispatcher" "1" "$(grep -cF '15|o/r|77|runtime-pending-legacy|' "${STUB_DIR}/routes")"
for refused in "origin:interactive,hold-for-review" "origin:worker,hold-for-review,external-contributor" \
	"origin:worker,hold-for-review,no-takeover" "hold-for-review"; do
	_pmrp_route_held_pr 16 o/r 77 "$refused"
	check "Low completion preserves owner [${refused}]" "$((before_routes + 1))" "$(route_count)"
done
STUB_RISK=Medium
_pmrp_route_held_pr 17 o/r 77 "origin:interactive,origin:worker-takeover,hold-for-review"
check "Medium takeover routes completion" "$((before_routes + 2))" "$(route_count)"
STUB_LEVEL=self-assessed
_pmrp_route_held_pr 17 o/r 77 "$WORKER_LABELS"
check "completed Medium requests guarded lift" "lift" "$(<"${STUB_DIR}/lifts")"
check "completed Medium launches no more workers" "$((before_routes + 2))" "$(route_count)"
printf 'keep\n' >"${STUB_DIR}/decision"
_pmrp_route_held_pr 18 o/r 77 "$WORKER_LABELS"
check "non-liftable completed scope remains held" "1" "$(wc -l <"${STUB_DIR}/lifts" | tr -d ' ')"

# GH#40607: a green High PR declared worker-eligible routes a verifier worker
# instead of an interactive notice; Critical, unclassified, interactive-owned
# or failed routes keep the interactive notice.
printf 'lift\n' >"${STUB_DIR}/decision"
export STUB_RISK=High STUB_LEVEL=runtime-pending STUB_VERIFIER=worker-eligible
before_routes=$(route_count)
before_sent=$(sent_count)
_pmrp_route_held_pr 30 o/r 77 "$WORKER_LABELS"
check "High worker-eligible routes a verifier worker" "1" "$(grep -cF "30|o/r|77|runtime-verify-high|${WORKER_LABELS}|${HEAD_B}" "${STUB_DIR}/routes")"
check "High worker-eligible sends no interactive notice" "$before_sent" "$(sent_count)"
check "verifier route logs that the hold is kept" "1" "$(grep -cF 'o/r#30@bbbbbbbbbbbb: verifier worker route rc=0' "$LOGFILE")"
STUB_RISK=Critical
_pmrp_route_held_pr 31 o/r 77 "$WORKER_LABELS"
check "Critical worker-eligible routes no worker" "$((before_routes + 1))" "$(route_count)"
check "Critical worker-eligible notifies interactively" "$((before_sent + 1))" "$(sent_count)"
STUB_RISK=High STUB_VERIFIER=""
_pmrp_route_held_pr 32 o/r 77 "$WORKER_LABELS"
check "unclassified High routes no worker" "$((before_routes + 1))" "$(route_count)"
check "unclassified High notifies interactively" "$((before_sent + 2))" "$(sent_count)"
STUB_VERIFIER=worker-eligible
_pmrp_route_held_pr 33 o/r 77 "origin:interactive,hold-for-review"
check "interactive-owned worker-eligible routes no worker" "$((before_routes + 1))" "$(route_count)"
printf '1\n' >"${STUB_DIR}/route_rc"
_pmrp_route_held_pr 34 o/r 77 "$WORKER_LABELS"
check "an unroutable verifier falls back to the interactive notice" "$((before_sent + 4))" "$(sent_count)"
rm -f "${STUB_DIR}/route_rc"
# Interactive verifiers get the first window on each eligible head.
_PMRP_VERIFY_HIGH_INTERACTIVE_SECONDS=1800
before_routes=$(route_count)
before_sent=$(sent_count)
_pmrp_route_held_pr 35 o/r 77 "$WORKER_LABELS"
check "an open interactive-first window routes no worker" "$before_routes" "$(route_count)"
check "an open interactive-first window notifies interactively" "$((before_sent + 1))" "$(sent_count)"
check "an open window logs when a worker may take it" "1" "$(grep -cF 'o/r#35@bbbbbbbbbbbb: interactive-first window' "$LOGFILE")"
_pmrp_route_held_pr 35 o/r 77 "$WORKER_LABELS"
check "a recheck inside the window routes no worker" "$before_routes" "$(route_count)"
check "a recheck inside the window sends no second notice" "$((before_sent + 1))" "$(sent_count)"
printf '%s %s\n' "$HEAD_B" "$(($(date +%s) - 1801))" >"${PULSE_RUNTIME_PENDING_NOTICE_STATE_DIR}/o__r-35.verify-high"
_pmrp_route_held_pr 35 o/r 77 "$WORKER_LABELS"
check "an elapsed window routes the verifier worker" "1" "$(grep -cF '35|o/r|77|runtime-verify-high|' "${STUB_DIR}/routes")"
printf '%s\n' "$HEAD_A" >"${STUB_DIR}/head"
_pmrp_route_held_pr 35 o/r 77 "$WORKER_LABELS"
check "a new head opens a new window" "1" "$(grep -cF '35|o/r|77|runtime-verify-high|' "${STUB_DIR}/routes")"
printf '%s\n' "$HEAD_B" >"${STUB_DIR}/head"
_PMRP_VERIFY_HIGH_INTERACTIVE_SECONDS=0
unset STUB_VERIFIER

# Exercise the real completion dispatcher and prompt, stubbing only GitHub and
# the already-covered CI branch lease/launcher. No worker or external write runs.
# shellcheck source=../pulse-merge-feedback-ci-repair.sh
source "${SCRIPTS_DIR}/pulse-merge-feedback-ci-repair.sh"
ln -s "${WORK}/helper.sh" "${WORK}/full-loop-helper.sh"
_PULSE_MERGE_DIR="$WORK"
printf 'lift\n' >"${STUB_DIR}/decision"
STUB_RISK=Low STUB_LEVEL=runtime-pending
gh() {
	printf '%s\tbranch\tfalse\t%s\n' "$HEAD_B" "$WORKER_LABELS"
	return 0
}
_ci_repair_hash_text() { printf 'completion-fingerprint\n'; return 0; }
_dispatch_ci_repair_session() {
	local pr="$1" repo="$2" issue="$3" head="$4" branch="$5" fingerprint="$6" reason="$7"
	_ci_repair_write_prompt "${WORK}/completion.md" "$repo" "$pr" "$issue" "$head" "$branch" "$fingerprint" "$reason"
	return $?
}
_dispatch_runtime_pending_completion_worker 19 o/r 77
check "real dispatcher prepares completion prompt" "0" "$?"
check "completion prompt regenerates existing PR evidence" "1" "$(grep -cF 'then rerun full-loop-helper.sh commit-and-pr' "${WORK}/completion.md")"
check "completion prompt names blocker protocol" "1" "$(grep -cF 'terminal blocker reason, naming the capability or secret name, never its value' "${WORK}/completion.md")"
check "completion prompt includes deferred Verification data" "1" "$(grep -cF 'no device available' "${WORK}/completion.md")"
STUB_RISK=High
_dispatch_runtime_pending_completion_worker 19 o/r 77
check "real completion dispatcher refuses High" "1" "$?"

# GH#40607: the real verifier dispatcher accepts only High worker-eligible PRs
# and writes the read-only verifier prompt.
_dispatch_ci_repair_session() {
	local pr="$1" repo="$2" issue="$3" head="$4" branch="$5" fingerprint="$6" reason="$7"
	printf '%s\n' "${_CI_REPAIR_RUNTIME_VERIFY_KIND:-}" >"${WORK}/verify-kind"
	_ci_repair_write_prompt "${WORK}/verify.md" "$repo" "$pr" "$issue" "$head" "$branch" "$fingerprint" "$reason"
	return $?
}
export STUB_RISK=High STUB_VERIFIER=worker-eligible
_dispatch_runtime_verify_high_worker 40 o/r 77
check "real verifier dispatcher accepts High worker-eligible" "0" "$?"
check "verifier dispatch names its kind" "runtime-verify-high" "$(<"${WORK}/verify-kind")"
check "verifier prompt records evidence through verify-runtime" "1" "$(grep -cF 'full-loop-helper.sh verify-runtime 40 o/r --testing' "${WORK}/verify.md")"
check "verifier prompt names the decline path" "1" "$(grep -cF 'verify-runtime 40 o/r --decline --testing' "${WORK}/verify.md")"
check "verifier prompt forbids credentials" "1" "$(grep -cF 'Never use credentials, secrets, external accounts' "${WORK}/verify.md")"
check "verifier prompt binds the exact head" "1" "$(grep -cF "Expected head: ${HEAD_B}" "${WORK}/verify.md")"
check "verifier kind does not leak to later dispatches" "" "${_CI_REPAIR_RUNTIME_VERIFY_KIND:-}"
STUB_RISK=Critical
_dispatch_runtime_verify_high_worker 40 o/r 77
check "real verifier dispatcher refuses Critical" "1" "$?"
STUB_RISK=High STUB_VERIFIER=interactive
_dispatch_runtime_verify_high_worker 40 o/r 77
check "real verifier dispatcher refuses an interactive classification" "1" "$?"
STUB_VERIFIER=worker-eligible
gh() {
	printf '%s\tbranch\tfalse\t%s\n' "$HEAD_A" "$WORKER_LABELS"
	return 0
}
_dispatch_runtime_verify_high_worker 40 o/r 77
check "real verifier dispatcher refuses a moved head" "1" "$?"
gh() {
	printf '%s\tbranch\tfalse\t%s\n' "$HEAD_B" "origin:worker,hold-for-review,no-takeover"
	return 0
}
_dispatch_runtime_verify_high_worker 40 o/r 77
check "real verifier dispatcher refuses no-takeover" "1" "$?"
unset STUB_VERIFIER

# GH#42546: stale interactive sessions idle past _PMRP_SESSION_ACTIVE_SECONDS
# do not suppress ATTENTION; newly active sessions on the same head receive
# one notice without re-notifying older sessions; unresolved heads escalate to
# ATTENTION past _PMRP_ATTENTION_ESCALATION_SECONDS.
printf 'lift\n' >"${STUB_DIR}/decision"
printf '%s\n' "$HEAD_A" >"${STUB_DIR}/head"
export STUB_RISK=Critical STUB_LEVEL=runtime-pending
now_ts=$(date +%s)
stale_ts=$((now_ts - 7200))
fresh_ts=$((now_ts - 60))
_PMRP_SESSION_ACTIVE_SECONDS=3600
_PMRP_ATTENTION_ESCALATION_SECONDS=3600

printf '[{"session_id":"ses_stale","kind":"antigravity","messageable":true,"repo":"o/r","last_activity_epoch":%s}]\n' "$stale_ts" >"${STUB_DIR}/sessions"
before_sent=$(sent_count)
_pmrp_route_held_pr 41 o/r
check "stale-only interactive session sends no notice" "$before_sent" "$(sent_count)"
check "stale-only interactive session logs ATTENTION" "1" "$(grep -cF 'ATTENTION: PR #41 in o/r is held as runtime-pending' "$LOGFILE")"

printf '[{"session_id":"ses_stale","kind":"antigravity","messageable":true,"repo":"o/r","last_activity_epoch":%s},{"session_id":"ses_fresh1","kind":"antigravity","messageable":true,"repo":"o/r","last_activity_epoch":%s}]\n' "$stale_ts" "$fresh_ts" >"${STUB_DIR}/sessions"
_pmrp_route_held_pr 41 o/r
check "fresh interactive session receives notice while stale is ignored" "$((before_sent + 1))" "$(sent_count)"
check "fresh notice targeted ses_fresh1" "ses_fresh1" "$(tail -n 1 "${STUB_DIR}/sent")"

printf '[{"session_id":"ses_fresh1","kind":"antigravity","messageable":true,"repo":"o/r","last_activity_epoch":%s},{"session_id":"ses_fresh2","kind":"antigravity","messageable":true,"repo":"o/r","last_activity_epoch":%s}]\n' "$fresh_ts" "$fresh_ts" >"${STUB_DIR}/sessions"
_pmrp_route_held_pr 41 o/r
check "newly active session on same head receives notice without re-notifying first" "$((before_sent + 2))" "$(sent_count)"
check "incremental notice targeted ses_fresh2 only" "ses_fresh2" "$(tail -n 1 "${STUB_DIR}/sent")"

_pmrp_route_held_pr 41 o/r
check "no second notice when all active sessions already notified" "$((before_sent + 2))" "$(sent_count)"
check "no premature unresolved ATTENTION before escalation window" "0" "$(grep -cF 'PR #41 in o/r is still held as runtime-pending' "$LOGFILE")"

printf '%s %s\n' "$HEAD_A" "$((now_ts - 3700))" >"${PULSE_RUNTIME_PENDING_NOTICE_STATE_DIR}/o__r-41.sent-at"
_pmrp_route_held_pr 41 o/r
check "unresolved escalation sends no duplicate session notice" "$((before_sent + 2))" "$(sent_count)"
check "unresolved head past escalation window logs ATTENTION" "1" "$(grep -cF 'ATTENTION: PR #41 in o/r is still held as runtime-pending' "$LOGFILE")"

if [[ "$FAILURES" -gt 0 ]]; then
	printf '%s failure(s)\n' "$FAILURES"
	exit 1
fi
printf 'All tests passed\n'
exit 0
