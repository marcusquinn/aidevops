#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression guard for GH#4011/GH#4012 and a private app meta issue's t2769
# no_work false trips.
#
# A stale active label + assignee with no dispatch claim comment can be cleaned
# up by stale recovery, but it is not evidence that a worker ever started. That
# recovery must not record stale_timeout/no_work fast-fails, or pre-launch
# canary failures can trip the t2769 no_work circuit breaker without worker
# evidence.

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${TEST_DIR}/.." && pwd)" || exit 1
REAL_HELPER="${SCRIPTS_DIR}/dispatch-dedup-helper.sh"

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s\n' "$name"
	[[ -n "$detail" ]] && printf '  %s\n' "$detail"
	return 0
}

TMP_DIR="$(mktemp -d -t stale-no-worker.XXXXXX)" || exit 1
trap 'rm -rf "$TMP_DIR"' EXIT

export LOGFILE="${TMP_DIR}/pulse.log"
SCRIPT_DIR="$TMP_DIR"
HELPER_PATH="${TMP_DIR}/dispatch-dedup-helper.sh"

cat >"$HELPER_PATH" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail

cmd="${1:-}"
shift || true

if [[ "$cmd" == "is-assigned" ]]; then
	case "${TEST_STALE_MODE:-no_worker}" in
	no_worker)
		printf '%s\n' 'STALE_RECOVERED: issue #2905 in exampleorg/examplerepo - unassigned runner (no dispatch claim comment found, no recent activity (threshold=600s, interactive=false))'
		exit 1
		;;
	prelaunch_canary)
		printf '%s\n' 'STALE_RECOVERED: issue #2905 in exampleorg/examplerepo - unassigned runner (no dispatch claim comment found, worker canary preflight failed before worktree pre-creation; will retry next cycle)'
		exit 1
		;;
	worker)
		printf '%s\n' 'STALE_RECOVERED: issue #2905 in exampleorg/examplerepo - unassigned runner (dispatch claim 900s old, last activity 900s old (threshold=600s, interactive=false))'
		exit 1
		;;
	live_owner)
		printf '%s\n' 'ASSIGNED: issue #2905 in exampleorg/examplerepo is assigned to runner live_worker=true durable_launch=true attempt_count=1'
		exit 0
		;;
	blocked_by)
		printf '%s\n' 'STALE_BLOCKED_BY_DEPENDENCY: issue #2905 in exampleorg/examplerepo - unassigned runner but kept status:blocked due to unresolved blocked-by (no_work)'
		exit 1
		;;
	terminal)
		printf '%s\n' 'STALE_ESCALATED: issue #2905 in exampleorg/examplerepo — unassigned runner, applied needs-maintainer-review'
		exit 1
		;;
	terminal_pr)
		printf '%s\n' 'STALE_PR_ESCALATED: issue #2905 in exampleorg/examplerepo — PR #456 preserved, applied needs-maintainer-review'
		exit 1
		;;
	*)
		printf '%s\n' 'ASSIGNED: issue #2905 in exampleorg/examplerepo is assigned to runner'
		exit 0
		;;
	esac
fi

if [[ "$cmd" == "classify-blocker" ]]; then
	signal="${1:-}"
	if [[ "$signal" == *"live_worker=true"* ]]; then
		printf 'dedup_active_claim_live_owner\n'
	else
		printf 'dedup_active_claim_unverified\n'
	fi
	exit 0
fi

exit 1
EOF
chmod +x "$HELPER_PATH"

# shellcheck source=../pulse-dispatch-dedup-layers.sh
source "${SCRIPTS_DIR}/pulse-dispatch-dedup-layers.sh"
# shellcheck source=../pulse-dispatch-core.sh
source "${SCRIPTS_DIR}/pulse-dispatch-core.sh"
# Sourced modules use SCRIPT_DIR for their own bootstrap; restore the fixture
# helper directory used by the Layer 6 tests below.
SCRIPT_DIR="$TMP_DIR"

FAST_FAIL_CALLS=0
LAST_FAST_FAIL=""
CLASSIFY_LOG="${TMP_DIR}/classify.log"
CONSOLIDATION_CALLS=0
LAST_CONSOLIDATION=""

reset_observations() {
	FAST_FAIL_CALLS=0
	LAST_FAST_FAIL=""
	CONSOLIDATION_CALLS=0
	LAST_CONSOLIDATION=""
	: >"$LOGFILE"
	: >"$CLASSIFY_LOG"
	return 0
}

test_active_claim_classifier_preserves_evidence() {
	local actual=""
	actual=$("$REAL_HELPER" classify-blocker 'ASSIGNED: live_worker=true durable_launch=true attempt_count=1')
	if [[ "$actual" != "dedup_active_claim_live_owner" ]]; then
		fail "active claim classifier identifies live owner" "actual=${actual}"
		return 0
	fi
	actual=$("$REAL_HELPER" classify-blocker 'STALE_RECOVERED stale_owner=true')
	if [[ "$actual" != "dedup_active_claim_stale_owner" ]]; then
		fail "active claim classifier identifies stale owner" "actual=${actual}"
		return 0
	fi
	actual=$("$REAL_HELPER" classify-blocker 'ASSIGNED: attempt_count=0 no dispatch claim comment found')
	if [[ "$actual" != "dedup_active_claim_zero_attempt" ]]; then
		fail "active claim classifier identifies zero-attempt claim" "actual=${actual}"
		return 0
	fi
	actual=$("$REAL_HELPER" classify-blocker 'skip from current pulse cycle current_cycle=true')
	if [[ "$actual" != "dedup_active_claim_current_cycle" ]]; then
		fail "active claim classifier identifies current-cycle suppression" "actual=${actual}"
		return 0
	fi
	pass "active claim classifier preserves live, stale, zero-attempt, and current-cycle evidence"
	return 0
}

test_live_owner_remains_blocked() {
	export TEST_STALE_MODE="live_owner"
	reset_observations
	local rc=0
	local output=""
	output=$(_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner") || rc=$?
	if [[ "$rc" -ne 0 || "$output" != *"live_worker=true"* ]]; then
		fail "live-owner active claim remains blocked" "rc=${rc} output=${output}"
		return 0
	fi
	if ! grep -q 'reason=dedup_active_claim_live_owner' "$LOGFILE" 2>/dev/null; then
		fail "live-owner active claim logs named evidence" "log: $(tr '\n' ' ' <"$LOGFILE")"
		return 0
	fi
	pass "live-owner active claim remains safely blocked"
	return 0
}

_route_terminal_breaker_to_consolidation() {
	local issue_number="$1"
	local repo_slug="$2"
	local breaker_source="$3"
	local breaker_detail="${4:-}"
	CONSOLIDATION_CALLS=$((CONSOLIDATION_CALLS + 1))
	LAST_CONSOLIDATION="${issue_number}|${repo_slug}|${breaker_source}|${breaker_detail}"
	return 0
}

fast_fail_record() {
	local issue_number="$1"
	local repo_slug="$2"
	local reason="$3"
	local provider="$4"
	local crash_type="$5"
	FAST_FAIL_CALLS=$((FAST_FAIL_CALLS + 1))
	LAST_FAST_FAIL="${issue_number}|${repo_slug}|${reason}|${provider}|${crash_type}"
	return 0
}

_classify_stale_recovery_crash_type() {
	local issue_number="$1"
	local repo_slug="$2"
	: "$issue_number" "$repo_slug"
	printf '%s|%s\n' "$issue_number" "$repo_slug" >>"$CLASSIFY_LOG"
	printf 'no_work'
	return 0
}

test_stale_recovery_without_claim_skips_fast_fail() {
	export TEST_STALE_MODE="no_worker"
	reset_observations
	local rc=0
	_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		fail "no-worker stale recovery continues dispatch" "expected rc=1, got rc=${rc}"
		return 0
	fi
	if [[ "$FAST_FAIL_CALLS" -ne 0 ]]; then
		fail "no-worker stale recovery skips fast-fail" "fast_fail_record called ${FAST_FAIL_CALLS} time(s): ${LAST_FAST_FAIL}"
		return 0
	fi
	if [[ -s "$CLASSIFY_LOG" ]]; then
		fail "no-worker stale recovery skips classifier" "classifier log: $(tr '\n' ' ' <"$CLASSIFY_LOG")"
		return 0
	fi
	if ! grep -q 'without worker evidence' "$LOGFILE" 2>/dev/null; then
		fail "no-worker stale recovery logs skip reason" "log: $(tr '\n' ' ' <"$LOGFILE")"
		return 0
	fi
	pass "no-worker stale recovery skips no_work fast-fail"
	return 0
}

test_prelaunch_canary_stale_recovery_skips_fast_fail() {
	export TEST_STALE_MODE="prelaunch_canary"
	reset_observations
	local rc=0
	_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		fail "prelaunch canary stale recovery continues dispatch" "expected rc=1, got rc=${rc}"
		return 0
	fi
	if [[ "$FAST_FAIL_CALLS" -ne 0 ]]; then
		fail "prelaunch canary stale recovery skips fast-fail" "fast_fail_record called ${FAST_FAIL_CALLS} time(s): ${LAST_FAST_FAIL}"
		return 0
	fi
	if [[ -s "$CLASSIFY_LOG" ]]; then
		fail "prelaunch canary stale recovery skips classifier" "classifier log: $(tr '\n' ' ' <"$CLASSIFY_LOG")"
		return 0
	fi
	if ! grep -q 'without worker evidence' "$LOGFILE" 2>/dev/null; then
		fail "prelaunch canary stale recovery logs skip reason" "log: $(tr '\n' ' ' <"$LOGFILE")"
		return 0
	fi
	pass "prelaunch canary stale recovery skips no_work fast-fail"
	return 0
}

test_stale_recovery_with_dispatch_claim_records_fast_fail() {
	export TEST_STALE_MODE="worker"
	reset_observations
	local rc=0
	_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		fail "worker stale recovery continues dispatch" "expected rc=1, got rc=${rc}"
		return 0
	fi
	if [[ "$(tr '\n' ' ' <"$CLASSIFY_LOG")" != "2905|exampleorg/examplerepo " ]]; then
		fail "worker stale recovery classifies crash type" "classifier log: $(tr '\n' ' ' <"$CLASSIFY_LOG")"
		return 0
	fi
	if [[ "$FAST_FAIL_CALLS" -ne 1 ]]; then
		fail "worker stale recovery records fast-fail" "fast_fail_record called ${FAST_FAIL_CALLS} time(s)"
		return 0
	fi
	if [[ "$LAST_FAST_FAIL" != "2905|exampleorg/examplerepo|stale_timeout||no_work" ]]; then
		fail "worker stale recovery fast-fail payload" "payload: ${LAST_FAST_FAIL}"
		return 0
	fi
	pass "worker stale recovery still records no_work fast-fail"
	return 0
}

test_stale_recovery_blocked_by_dependency_blocks_redispatch() {
	export TEST_STALE_MODE="blocked_by"
	reset_observations
	local rc=0
	_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner" || rc=$?

	if [[ "$rc" -ne 0 ]]; then
		fail "blocked-by stale recovery blocks redispatch" "expected rc=0, got rc=${rc}"
		return 0
	fi
	if [[ "$FAST_FAIL_CALLS" -ne 0 ]]; then
		fail "blocked-by stale recovery skips fast-fail" "fast_fail_record called ${FAST_FAIL_CALLS} time(s): ${LAST_FAST_FAIL}"
		return 0
	fi
	if ! grep -q 'unresolved blocked-by dependency' "$LOGFILE" 2>/dev/null; then
		fail "blocked-by stale recovery logs redispatch block" "log: $(tr '\n' ' ' <"$LOGFILE")"
		return 0
	fi
	pass "blocked-by stale recovery blocks redispatch"
	return 0
}

test_terminal_stale_recovery_routes_consolidation_and_blocks() {
	export TEST_STALE_MODE="terminal"
	reset_observations
	local rc=0
	_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner" || rc=$?

	if [[ "$rc" -ne 0 ]]; then
		fail "terminal stale recovery blocks redispatch" "expected rc=0, got rc=${rc}"
		return 0
	fi
	if [[ "$CONSOLIDATION_CALLS" -ne 1 || "$LAST_CONSOLIDATION" != 2905\|exampleorg/examplerepo\|stale-recovery-threshold\|STALE_ESCALATED:* ]]; then
		fail "terminal stale recovery routes consolidation once" \
			"calls=${CONSOLIDATION_CALLS} payload=${LAST_CONSOLIDATION}"
		return 0
	fi
	pass "terminal stale recovery routes consolidation once and blocks redispatch"
	return 0
}

test_terminal_pr_checkpoint_routes_existing_consolidation_guard() {
	export TEST_STALE_MODE="terminal_pr"
	reset_observations
	local rc=0
	_dedup_layer6_assignee_and_stale "2905" "exampleorg/examplerepo" "runner" || rc=$?

	if [[ "$rc" -ne 0 ]]; then
		fail "terminal PR checkpoint blocks redispatch" "expected rc=0, got rc=${rc}"
		return 0
	fi
	if [[ "$CONSOLIDATION_CALLS" -ne 1 || "$LAST_CONSOLIDATION" != 2905\|exampleorg/examplerepo\|stale-pr-checkpoint\|STALE_PR_ESCALATED:* ]]; then
		fail "terminal PR checkpoint routes existing consolidation guard" \
			"calls=${CONSOLIDATION_CALLS} payload=${LAST_CONSOLIDATION}"
		return 0
	fi
	pass "terminal PR checkpoint routes consolidation guard and blocks redispatch"
	return 0
}

test_worker_draft_checkpoint_reaches_stale_guard_and_stays_blocked() {
	local result=""
	result=$(
		(
			local calls=""
			_dedup_layer1_ledger_check() { return 1; }
			_dedup_layer2_process_match() { return 1; }
			_dedup_layer3_title_match() { return 1; }
			_dedup_layer4_pr_evidence() { calls="${calls}4,"; return 2; }
			_dedup_layer5_dispatch_comment() { calls="${calls}5,"; return 1; }
			_dedup_layer6_assignee_and_stale() { calls="${calls}6,"; return 1; }

			local rc=0
			check_dispatch_dedup "2905" "exampleorg/examplerepo" "Issue #2905" "stale draft" "runner" || rc=$?
			printf '%s|%s' "$rc" "$calls"
		)
	)

	if [[ "$result" == "0|4,5,6," ]]; then
		pass "worker draft checkpoint reaches stale guard and cannot redispatch"
	else
		fail "worker draft checkpoint reaches stale guard and cannot redispatch" "result=${result}"
	fi
	return 0
}

test_protected_draft_remains_immediate_pr_block() {
	local result=""
	result=$(
		(
			local calls=""
			_dedup_layer1_ledger_check() { return 1; }
			_dedup_layer2_process_match() { return 1; }
			_dedup_layer3_title_match() { return 1; }
			_dedup_layer4_pr_evidence() { calls="${calls}4,"; return 0; }
			_dedup_layer5_dispatch_comment() { calls="${calls}5,"; return 1; }
			_dedup_layer6_assignee_and_stale() { calls="${calls}6,"; return 1; }

			local rc=0
			check_dispatch_dedup "2905" "exampleorg/examplerepo" "Issue #2905" "protected draft" "runner" || rc=$?
			printf '%s|%s' "$rc" "$calls"
		)
	)

	if [[ "$result" == "0|4," ]]; then
		pass "protected draft remains an immediate PR evidence block"
	else
		fail "protected draft remains an immediate PR evidence block" "result=${result}"
	fi
	return 0
}

# Capture the real normal-recovery audit comment without external writes. Call
# inside the test subshell; the caller owns `recovered` and `recovery_body`.
_stub_recovery_capture() {
	_stale_recovery_final_evidence_recheck() { return 0; }
	# GH#38111: no input circuit here. Its unreadable-comments fail-closed
	# hold (#37819) is covered by test-stale-recovery-blocked-by-recheck.sh.
	_stale_recovery_has_input_circuit() { return 1; }
	set_issue_status() { return 0; }
	_stale_recovery_verify_transition() { return 0; }
	aidevops_ops_marker() { return 0; }
	gh_issue_comment() { recovery_body="$*"; return 0; }
	_recover_stale_assignment() {
		local issue="$1" repo="$2" assignees="$3" reason="$4"
		recovered=$((recovered + 1))
		_stale_recovery_apply "$issue" "$repo" "$assignees" "$reason" >/dev/null
		return 0
	}
	return 0
}

test_remote_branch_liveness() {
	local result=""
	result=$(
		(
			# shellcheck source=../dispatch-dedup-stale.sh
			source "${SCRIPTS_DIR}/dispatch-dedup-stale.sh"
			SCRIPT_DIR="$SCRIPTS_DIR"
			STALE_ASSIGNMENT_THRESHOLD_SECONDS=600
			local tip_date=9880 branch_name="feature/auto-x-gh2905"
			local api_failed=false dispatch_ts=1000 activity_ts=1000
			local comments='[]' recovered=0 recovery_body=""
			local api_log="${TMP_DIR}/branch-api.log"
			date() { printf '10000\n'; return 0; }
			_ts_to_epoch() { local ts="$1"; printf '%s\n' "${ts:-0}"; return 0; }
			gh() {
				local args="$*"
				printf '%s\n' "$args" >>"$api_log"
				[[ "$api_failed" == true ]] && return 1
				# Pair case-pattern parentheses for Bash 3.2 inside nested $().
				case "$args" in
				(*git/matching-refs/heads/*)
					jq -nc --arg branch "$branch_name" '[[{ref:"refs/heads/main",object:{sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}],[{ref:("refs/heads/"+$branch),object:{sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]]'
					;;
				(*git/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa*) printf '%s\n' "$tip_date" ;;
				(*) return 1 ;;
				esac
				return 0
			}
			_interactive_claim_fence_blocks_dispatch() { return 1; }
			_stale_assignment_fetch_comments_json() { printf '%s' "$comments"; return 0; }
			_stale_assignment_load_threshold_context() {
				_STALE_CONTEXT_INTERACTIVE=false
				_STALE_CONTEXT_THRESHOLD=600
				_STALE_CONTEXT_CREATED_AT=1
				_STALE_CONTEXT_UPDATED_AT=1000
				return 0
			}
			_issue_too_young_for_staleness() { return 1; }
			_stale_assignment_latest_dispatch_ts() { printf '%s' "$dispatch_ts"; return 0; }
			_stale_assignment_latest_activity_ts() { printf '%s' "$activity_ts"; return 0; }
			_stale_assignment_has_recent_open_pr_activity() { return 1; }
			_stale_recovery_has_unresolved_blocked_by() { return 1; }
			_stale_recovery_fetch_comments_pages() { printf '[[]]'; return 0; }
			# The final takeover check independently protects a newly pushed tip.
			if _stale_recovery_final_evidence_recheck 2905 owner/repo "" true; then
				printf 'final recheck ignored recent push'; exit 1
			fi
			_stub_recovery_capture
			if _is_stale_assignment 2905 owner/repo runner; then
				printf '120s-old branch was recovered'; exit 1
			fi
			[[ "$recovered" -eq 0 ]] || exit 1
			tip_date=2800
			_is_stale_assignment 2905 owner/repo runner || exit 1
			[[ "$recovered" -eq 1 && "$recovery_body" == *"Last pushed issue branch: feature/auto-x-gh2905 (commit aaaa"* ]] || exit 1
			# Matching the numeric issue boundary excludes another issue's branch.
			branch_name="feature/auto-x-gh29050"
			tip_date=9880
			: >"$api_log"
			_is_stale_assignment 2905 owner/repo runner || exit 1
			if grep -q 'git/commits/' "$api_log"; then exit 1; fi
			[[ -z "$_STALE_BRANCH_CHECKPOINT" ]] || exit 1
			# A trusted dispatch can name a branch outside the automatic convention.
			branch_name="feature/custom"
			comments='[{"author_association":"COLLABORATOR","created_at":"1000","body":"DISPATCH_CLAIM branch=feature/custom"}]'
			if _is_stale_assignment 2905 owner/repo runner; then exit 1; fi
			comments='[{"author_association":"NONE","created_at":"1000","body":"DISPATCH_CLAIM branch=feature/custom"}]'
			_is_stale_assignment 2905 owner/repo runner || exit 1
			# No-claim assignments still honor pushed work, and API failure is not death.
			comments='[]'
			branch_name="feature/auto-x-gh2905"
			dispatch_ts=""
			if _is_stale_assignment 2905 owner/repo runner; then exit 1; fi
			api_failed=true
			if _is_stale_assignment 2905 owner/repo runner; then exit 1; fi
			# Ordinary recent issue activity must not spend branch lookup budget.
			: >"$api_log"
			activity_ts=9880
			if _is_stale_assignment 2905 owner/repo runner; then exit 1; fi
			[[ ! -s "$api_log" ]] || exit 1
			printf 'ok'
		)
	) || true
	if [[ "$result" == "ok" ]]; then
		pass "branch pushes protect ownership; old tips survive in recovery evidence"
	else
		fail "remote branch liveness and recovery evidence" "$result"
	fi
	return 0
}

# GH#43653: replay many old matching tips through the cold scan and the final
# takeover fence. Refs are listed live both times; commit dates are not reread.
# Helpers run inside the test subshell and share its locals (dynamic scope).
_replay_write_tips() {
	local tips="$1"
	local i=0 sha=""
	: >"$tips"
	for ((i = 1; i <= 120; i++)); do
		sha=$(printf '%040x' "$i")
		# The newest old tip sits mid-list so ordering cannot hide it.
		if [[ "$i" -eq 77 ]]; then
			printf 'feature/auto-%s-gh2905\t%s\t2950\n' "$i" "$sha" >>"$tips"
		else
			printf 'feature/auto-%s-gh2905\t%s\t%s\n' "$i" "$sha" "$((2000 + i))" >>"$tips"
		fi
	done
	# A recent tip on another issue's branch must never be considered.
	printf 'feature/auto-x-gh29050\t%040x\t9990\n' 999 >>"$tips"
	return 0
}

_replay_install_gh_stub() {
	gh() {
		local args="$*" want=""
		printf '%s\n' "$args" >>"$api_log"
		# Pair case-pattern parentheses for Bash 3.2 inside nested $().
		case "$args" in
		(*git/matching-refs/heads/*)
			[[ "$refs_failed" == true ]] && return 1
			jq -Rsc '[split("\n")[] | select(length > 0) | split("\t") | {ref: ("refs/heads/" + .[0]), object: {sha: .[1]}}] | [.]' "$tips"
			;;
		(*graphql*)
			[[ "$graphql_enabled" == true ]] || return 1
			want=$(printf '%s' "$args" | grep -oE 'oid:"[0-9a-f]{40}"' | tr -d '"' | cut -d: -f2 | tr '\n' ' ')
			jq -Rsc --arg want " $want" '{data: {repository: ([split("\n")[] | select(length > 0) | split("\t")
				| select(. as $t | $want | contains(" " + $t[1] + " ")) | {key: ("c" + .[1]), value: {oid: .[1], committedDate: .[2]}}] | from_entries)}}' "$tips"
			;;
		(*git/commits/*)
			want="${args#*git/commits/}"
			awk -F '\t' -v sha="${want%% *}" '$2 == sha { print $3; found = 1 } END { exit found ? 0 : 1 }' "$tips" || return 1
			;;
		(*) return 1 ;;
		esac
		return 0
	}
	return 0
}

_replay_install_stubs() {
	date() { printf '10000\n'; return 0; }
	_ts_to_epoch() { local ts="$1"; [[ "$ts" =~ ^[0-9]+$ ]] || ts=0; printf '%s\n' "$ts"; return 0; }
	_interactive_claim_fence_blocks_dispatch() { return 1; }
	_stale_assignment_fetch_comments_json() { printf '[]'; return 0; }
	_stale_assignment_load_threshold_context() {
		_STALE_CONTEXT_INTERACTIVE=false
		_STALE_CONTEXT_THRESHOLD=600
		_STALE_CONTEXT_CREATED_AT=1
		_STALE_CONTEXT_UPDATED_AT=1000
		return 0
	}
	_issue_too_young_for_staleness() { return 1; }
	_stale_assignment_latest_dispatch_ts() { printf '1000'; return 0; }
	_stale_assignment_latest_activity_ts() { printf '1000'; return 0; }
	_stale_assignment_has_recent_open_pr_activity() { return 1; }
	_stale_recovery_fetch_comments_pages() { printf '[[]]'; return 0; }
	# Production recovery reaches the same final fence before any mutation;
	# $between simulates a change that lands between the two scans.
	_recover_stale_assignment() {
		local issue="$1" repo="$2"
		counts[${#counts[@]}]="$(grep -c 'git/commits/' "$api_log")/$(grep -c graphql "$api_log")"
		case "$between" in
		(move)
			awk -F '\t' -v OFS='\t' -v sha="$(printf '%040x' 555)" '$1 == "feature/auto-5-gh2905" { $2 = sha; $3 = 9950 } 1' "$tips" >"${tips}.new"
			mv "${tips}.new" "$tips"
			;;
		(add) printf 'feature/new-gh2905\t%040x\t9960\n' 556 >>"$tips" ;;
		(refs) refs_failed=true ;;
		esac
		_stale_recovery_final_evidence_recheck "$issue" "$repo" "" true || return 1
		recovered=$((recovered + 1))
		return 0
	}
	_replay_install_gh_stub
	return 0
}

# Counts are "<REST commit reads>/<GraphQL group reads>" after the cold scan
# (counts[0]) and after the final fence (whole log).
_replay_assert_counts() {
	local label="$1" want_cold="$2" want_total="$3"
	local total="" refs_reads=""
	total="$(grep -c 'git/commits/' "$api_log")/$(grep -c graphql "$api_log")"
	refs_reads=$(grep -c 'matching-refs' "$api_log")
	if [[ "${counts[0]:-}" != "$want_cold" || "$total" != "$want_total" || "$refs_reads" -ne 2 ]]; then
		printf '%s counts cold=%s total=%s refs=%s' "$label" "${counts[0]:-}" "$total" "$refs_reads"
		return 1
	fi
	if [[ "$_STALE_BRANCH_CHECKPOINT" != "feature/auto-77-gh2905 (commit $(printf '%040x' 77), committed 2950)" ]]; then
		printf '%s checkpoint=%s' "$label" "$_STALE_BRANCH_CHECKPOINT"
		return 1
	fi
	if [[ -n "$_STALE_COMMIT_DATE_CACHE" ]]; then
		printf '%s cache survived attempt' "$label"
		return 1
	fi
	return 0
}

_replay_fence_blocks_takeover() {
	cp "$tips" "${tips}.orig"
	for between in move add refs; do
		cp "${tips}.orig" "$tips"
		refs_failed=false
		: >"$api_log"
		if _is_stale_assignment 2905 owner/repo runner; then
			printf 'takeover after %s' "$between"
			return 1
		fi
		# Only the new or moved tip needs one more grouped date read.
		if [[ "$between" != refs && "$(grep -c graphql "$api_log")" -ne 4 ]]; then
			printf '%s graphql reads' "$between"
			return 1
		fi
		if [[ "$(grep -c 'matching-refs' "$api_log")" -ne 2 || "$recovered" -ne 2 ]]; then
			printf '%s fence' "$between"
			return 1
		fi
		if grep -qiE 'DELETE|git/refs/' "$api_log"; then
			printf 'branch mutation attempted'
			return 1
		fi
	done
	return 0
}

test_large_branch_replay_reuses_commit_dates() {
	local result=""
	result=$(
		(
			# shellcheck source=../dispatch-dedup-stale.sh
			source "${SCRIPTS_DIR}/dispatch-dedup-stale.sh"
			SCRIPT_DIR="$SCRIPTS_DIR"
			STALE_ASSIGNMENT_THRESHOLD_SECONDS=600
			local api_log="${TMP_DIR}/replay-api.log" tips="${TMP_DIR}/replay-tips.tsv"
			local graphql_enabled=false refs_failed=false recovered=0 between=""
			local -a counts=()
			_replay_write_tips "$tips"
			_replay_install_stubs
			# Legacy REST fallback (GraphQL refused): the final scan reuses every
			# cold-read date instead of reading all 120 commits again.
			: >"$api_log"
			_is_stale_assignment 2905 owner/repo runner || { printf 'rest replay not recovered'; exit 1; }
			_replay_assert_counts rest "120/1" "120/1" || exit 1
			# Bounded groups: 120 tips cost three grouped reads and no REST reads.
			graphql_enabled=true
			counts=()
			: >"$api_log"
			_is_stale_assignment 2905 owner/repo runner || { printf 'batched replay not recovered'; exit 1; }
			_replay_assert_counts batched "0/3" "0/3" || exit 1
			[[ "$recovered" -eq 2 ]] || exit 1
			# A moved tip, a new branch, or an incomplete live listing at the fence
			# all block takeover.
			_replay_fence_blocks_takeover || exit 1
			printf 'ok before=240 REST reads, after=120 REST reads (fallback) or 3 grouped reads'
		)
	) || true
	if [[ "$result" == ok* ]]; then
		pass "large branch replay reuses commit dates and rechecks live refs (${result#ok })"
	else
		fail "large branch replay reuses commit dates and rechecks live refs" "$result"
	fi
	return 0
}

test_remote_branch_liveness
test_large_branch_replay_reuses_commit_dates
test_active_claim_classifier_preserves_evidence
test_live_owner_remains_blocked
test_stale_recovery_without_claim_skips_fast_fail
test_prelaunch_canary_stale_recovery_skips_fast_fail
test_stale_recovery_with_dispatch_claim_records_fast_fail
test_stale_recovery_blocked_by_dependency_blocks_redispatch
test_terminal_stale_recovery_routes_consolidation_and_blocks
test_terminal_pr_checkpoint_routes_existing_consolidation_guard
test_worker_draft_checkpoint_reaches_stale_guard_and_stays_blocked
test_protected_draft_remains_immediate_pr_block

printf '\nTests run: %s failed: %s\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
