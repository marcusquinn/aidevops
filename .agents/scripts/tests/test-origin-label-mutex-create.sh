#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-origin-label-mutex-create.sh — t3088 regression guard.
#
# Companion to test-origin-label-exclusion.sh (which guards EDIT-path
# sibling-removal via set_origin_label). This test guards the CREATE path:
# gh_create_pr / gh_create_issue must produce EXACTLY ONE origin label, never
# two.
#
# Failure motivating this test: marcusquinn/aidevops#21862 (PR #21825
# accumulated both origin:interactive AND origin:worker on creation because
# two independent code paths each appended a --label "origin:*" flag with
# divergent values — full-loop-helper.sh's hand-rolled headless-env check
# disagreed with detect_session_origin() in shared-gh-wrappers-session.sh).
#
# Four layers tested:
#
#   A. _gh_wrapper_args_have_origin_label — argv inspection helper used by
#      the wrapper's defence-in-depth guard (Fix 3).
#   B. gh_create_pr / gh_create_issue — wrapper self-injects origin label
#      ONLY when the caller has not already specified one (Fix 3).
#   C. full-loop-helper.sh / full-loop-helper-commit.sh — _create_pr no
#      longer passes its own --label "$origin_label" (Fix 2), and the upstream
#      origin_label computation now uses canonical session_origin_label() so
#      env-var divergence with detect_session_origin() is impossible (Fix 1).
#   D. set_origin_label — any failed GraphQL edit attempts the equivalent REST
#      mutex mutation before returning failure (GH#28029).

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# Sandbox HOME so sourcing is side-effect-free
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/supervisor"

# Mock gh that records its arguments and prints a fake URL on create.
# IMPORTANT: GH_RECORD_FILE must be exported so the gh-subshell call inside
# the wrappers (gh pr create runs in $(...) ) sees it. Without export, the
# mock writes to an empty $GH_RECORD_FILE and the recorder log silently stays
# empty — wasted hours of debugging during the canonical t3088 fix.
export GH_RECORD_FILE="${TEST_ROOT}/gh_calls.log"
MOCK_BIN_DIR="${TEST_ROOT}/mockbin"
mkdir -p "$MOCK_BIN_DIR"
cat >"${MOCK_BIN_DIR}/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${GH_RECORD_FILE}"
if [[ -n "${GH_ARGV_RECORD_FILE:-}" ]]; then
	for arg in "$@"; do
		printf '<%s>\n' "$arg" >>"${GH_ARGV_RECORD_FILE}"
	done
fi
# pr/issue create paths print a URL on stdout for caller capture
case "$1 $2" in
"pr create")
	if [[ "${MOCK_PR_CREATE_MUTATION_FAILURE:-0}" == "1" ]]; then
		printf 'pull request update failed: GraphQL: external contributor cannot update the pull request\n' >&2
		exit 1
	fi
	echo "https://github.com/o/r/pull/0"
	;;
"issue create")
	echo "https://github.com/o/r/pull/0"
	;;
"pr list")
	printf '%s\n' "${MOCK_RECOVERED_PR_URL:-}"
	;;
"pr ready")
	exit "${MOCK_PR_READY_RC:-0}"
	;;
esac
exit 0
MOCK
chmod +x "${MOCK_BIN_DIR}/gh"
export PATH="${MOCK_BIN_DIR}:${PATH}"

# Stub helpers that wrappers may invoke during create paths
mkdir -p "${MOCK_BIN_DIR}"
for stub in gh-signature-helper.sh _ensure_origin_labels_for_args; do
	:
done

# Source the wrapper library under test. shared-gh-wrappers.sh is the
# orchestrator that source-loads create + session sub-libraries.
SHARED_GH="${TEST_SCRIPTS_DIR}/shared-gh-wrappers.sh"
if [[ ! -f "$SHARED_GH" ]]; then
	echo "FAIL setup: ${SHARED_GH} not found" >&2
	exit 1
fi
# shellcheck source=/dev/null
source "$SHARED_GH" >/dev/null 2>&1 || true

# Stub _ensure_origin_labels_for_args (no-op — we don't care about label
# provisioning, only about which --label flags reach gh)
_ensure_origin_labels_for_args() { return 0; }

# Record derived status-label provisioning in call order (GH#34003). The real
# contract reconciliation has its own suite (test-status-label-state-machine.sh).
ensure_status_labels_exist() {
	printf 'ensure-status %s\n' "$1" >>"${GH_RECORD_FILE}"
	return "${MOCK_ENSURE_STATUS_RC:-0}"
}

# Stub _gh_wrapper_auto_sig (no-op — bypasses signature footer modification
# so we don't have to plumb a fake helper path)
_gh_wrapper_auto_sig() {
	_GH_WRAPPER_SIG_MODIFIED_ARGS=("$@")
	return 0
}

# Stub _gh_validate_edit_args (always pass — body validation isn't under test)
_gh_validate_edit_args() { return 0; }

# Privacy/write-policy and durable readback have dedicated suites. This harness
# inspects only the exact create argv emitted by the wrapper.
_gh_guard_public_write_args() { return 0; }
_gh_create_pr_origin_is_exact() {
	if [[ -n "${MOCK_ORIGIN_RC:-}" ]]; then
		return "$MOCK_ORIGIN_RC"
	fi
	if [[ "${MOCK_ORIGIN_EXACT:-1}" == "1" ]]; then
		return 0
	fi
	return 1
}
_gh_lock_created_auto_dispatch_issue() { return 0; }

# Stub _gh_should_fallback_to_rest (never fall back — REST path adds noise)
_gh_should_fallback_to_rest() { return 1; }

# Stub _gh_auto_link_sub_issue (no-op — sub-issue linkage isn't under test)
_gh_auto_link_sub_issue() { return 0; }

# Stub _gh_wrapper_auto_assignee (returns empty so issue create takes
# the simple path — assignee logic isn't under test)
_gh_wrapper_auto_assignee() { return 0; }

# Stub TODO derivation hooks. Most tests leave these empty; B'9 sets env vars
# to simulate TODO.md-derived labels without depending on a repository TODO.md.
_gh_wrapper_extract_task_id_from_title() {
	[[ -n "${TEST_TODO_TASK_ID:-}" ]] && printf '%s' "$TEST_TODO_TASK_ID"
	return 0
}
_gh_wrapper_derive_todo_labels() {
	local task_id="$1"
	[[ -n "$task_id" && -n "${TEST_TODO_DERIVED_LABELS:-}" ]] && printf '%s' "$TEST_TODO_DERIVED_LABELS"
	return 0
}

# Stub session_origin_label so we can deterministically control what the
# wrapper would self-inject. Tests call it via env var SESSION_ORIGIN_OVERRIDE.
session_origin_label() {
	printf '%s' "${SESSION_ORIGIN_OVERRIDE:-origin:interactive}"
}
detect_session_origin() {
	case "${SESSION_ORIGIN_OVERRIDE:-origin:interactive}" in
	origin:worker) printf '%s' "worker" ;;
	origin:worker-takeover) printf '%s' "worker-takeover" ;;
	*) printf '%s' "interactive" ;;
	esac
}

reset_recorder() { : >"${GH_RECORD_FILE}"; }

count_origin_labels_in_log() {
	# Count distinct origin:* labels that would actually reach GitHub
	# from the most recent gh call. Treats comma-separated --label values
	# the same way gh does (one label per comma-segment), so
	#   --label bug,origin:worker         → 1 origin label
	#   --label origin:worker --label origin:interactive → 2
	#   --label origin:worker,origin:interactive          → 2 (would be a bug)
	local last
	last=$(tail -1 "${GH_RECORD_FILE}" 2>/dev/null || true)
	[[ -z "$last" ]] && {
		printf '0'
		return 0
	}
	# Replace commas with spaces, then tokenise on whitespace and count
	# tokens beginning with origin:.
	local normalised="${last//,/ }"
	local count=0
	# shellcheck disable=SC2206
	local tokens=($normalised)
	for tok in "${tokens[@]}"; do
		[[ "$tok" == origin:* ]] && count=$((count + 1))
	done
	printf '%d' "$count"
}

count_status_labels_in_log() {
	local last
	last=$(tail -1 "${GH_RECORD_FILE}" 2>/dev/null || true)
	[[ -z "$last" ]] && {
		printf '0'
		return 0
	}
	local normalised="${last//,/ }"
	local count=0
	# shellcheck disable=SC2206
	local tokens=($normalised)
	local tok
	for tok in "${tokens[@]}"; do
		[[ "$tok" == status:* ]] && count=$((count + 1))
	done
	printf '%d' "$count"
	return 0
}

# ---------------------------------------------------------------------------
# Layer A: _gh_wrapper_args_have_origin_label
# ---------------------------------------------------------------------------

# A1: detects --label origin:worker (space form)
if _gh_wrapper_args_have_origin_label --label "origin:worker" --title "x"; then
	print_result "A1: detects --label origin:worker (space form)" 0
else
	print_result "A1: detects --label origin:worker (space form)" 1 "expected 0, got 1"
fi

# A2: detects --label=origin:interactive (= form)
if _gh_wrapper_args_have_origin_label --title "x" --label=origin:interactive; then
	print_result "A2: detects --label=origin:interactive (= form)" 0
else
	print_result "A2: detects --label=origin:interactive (= form)" 1 "expected 0"
fi

# A3: detects origin label inside comma-separated list
if _gh_wrapper_args_have_origin_label --label "bug,auto-dispatch,origin:worker"; then
	print_result "A3: detects origin label in comma list" 0
else
	print_result "A3: detects origin label in comma list" 1 "expected 0"
fi

# A4: detects origin:worker-takeover
if _gh_wrapper_args_have_origin_label --label "origin:worker-takeover"; then
	print_result "A4: detects origin:worker-takeover" 0
else
	print_result "A4: detects origin:worker-takeover" 1 "expected 0"
fi

# A5: returns 1 when no origin label is present
if ! _gh_wrapper_args_have_origin_label --label "bug" --label "auto-dispatch" --title "x"; then
	print_result "A5: returns 1 when no origin label present" 0
else
	print_result "A5: returns 1 when no origin label present" 1 "false positive"
fi

# A6: returns 1 with no --label flags at all
if ! _gh_wrapper_args_have_origin_label --title "x" --body "y"; then
	print_result "A6: returns 1 with no --label flags" 0
else
	print_result "A6: returns 1 with no --label flags" 1 "false positive"
fi

# A7: does NOT match a label that merely contains origin: as a substring
# (defensive — we anchor on commas so labels like "no-origin:worker" don't
# false-match. They shouldn't exist, but the helper should be precise.)
if ! _gh_wrapper_args_have_origin_label --label "thing-origin:worker-no"; then
	print_result "A7: does not false-match substring" 0
else
	# Note: current implementation matches on ,origin:* with comma anchors,
	# so this test verifies the anchor logic. If this fails, the helper has
	# loosened to a substring match which would also flag legitimate non-origin
	# labels containing "origin:" as a fragment.
	print_result "A7: does not false-match substring" 1 "loose substring match"
fi

# ---------------------------------------------------------------------------
# Layer B: gh_create_pr defence-in-depth
# ---------------------------------------------------------------------------

# B1: no caller origin → wrapper injects session origin (exactly one)
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" >/dev/null 2>&1
n=$(count_origin_labels_in_log)
if [[ "$n" == "1" ]]; then
	print_result "B1: gh_create_pr with no caller origin → exactly 1 label" 0
else
	print_result "B1: gh_create_pr with no caller origin → exactly 1 label" 1 \
		"got $n labels in: $(tail -1 "$GH_RECORD_FILE")"
fi

# B2: caller passes origin:worker → wrapper does NOT add session origin
# (would otherwise produce 2 if session is interactive)
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" \
	--label "origin:worker" >/dev/null 2>&1
n=$(count_origin_labels_in_log)
if [[ "$n" == "1" ]]; then
	# Also verify it's the caller's choice that won (worker, not interactive)
	last=$(tail -1 "$GH_RECORD_FILE")
	if [[ "$last" == *"origin:worker"* && "$last" != *"origin:interactive"* ]]; then
		print_result "B2: gh_create_pr respects caller origin:worker (no dup)" 0
	else
		print_result "B2: gh_create_pr respects caller origin:worker (no dup)" 1 \
			"caller intent overridden: $last"
	fi
else
	print_result "B2: gh_create_pr respects caller origin:worker (no dup)" 1 \
		"got $n labels in: $(tail -1 "$GH_RECORD_FILE")"
fi

# B3: caller passes origin:interactive while session is worker → caller wins
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" \
	--label "origin:interactive" >/dev/null 2>&1
n=$(count_origin_labels_in_log)
if [[ "$n" == "1" ]]; then
	last=$(tail -1 "$GH_RECORD_FILE")
	if [[ "$last" == *"origin:interactive"* && "$last" != *"origin:worker"* ]]; then
		print_result "B3: gh_create_pr respects caller origin:interactive over session origin:worker" 0
	else
		print_result "B3: gh_create_pr respects caller origin:interactive over session origin:worker" 1 \
			"caller intent overridden: $last"
	fi
else
	print_result "B3: gh_create_pr respects caller origin:interactive over session origin:worker" 1 \
		"got $n labels in: $(tail -1 "$GH_RECORD_FILE")"
fi

# B4: caller passes origin in a comma-list → wrapper still skips self-injection
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" \
	--label "bug,origin:worker" >/dev/null 2>&1
n=$(count_origin_labels_in_log)
if [[ "$n" == "1" ]]; then
	print_result "B4: gh_create_pr respects origin in comma-list (no dup)" 0
else
	print_result "B4: gh_create_pr respects origin in comma-list (no dup)" 1 \
		"got $n labels in: $(tail -1 "$GH_RECORD_FILE")"
fi

# B5: caller origin must not leave an empty argv element before gh pr create.
# Regression for GH#22022: the guarded array expansion emitted "" when
# _origin_label_args was empty, so gh failed with: unknown argument "".
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_calls.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" \
	--label "origin:interactive" >/dev/null 2>&1
if grep -qx '<>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B5: gh_create_pr caller origin passes no empty argv element" 1 \
		"empty argv element reached gh: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B5: gh_create_pr caller origin passes no empty argv element" 0
fi
unset GH_ARGV_RECORD_FILE

# B6: interactive gh_create_pr defaults to draft unless finalisation was explicit.
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_pr_draft_default.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" >/dev/null 2>&1
if grep -qx '<--draft>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B6: gh_create_pr defaults interactive PRs to draft" 0
else
	print_result "B6: gh_create_pr defaults interactive PRs to draft" 1 \
		"--draft missing from argv: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
fi
unset GH_ARGV_RECORD_FILE

# B7: worker-origin gh_create_pr remains ready for automated worker throughput.
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_pr_worker_ready.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" >/dev/null 2>&1
if grep -qx '<--draft>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B7: gh_create_pr leaves worker PRs non-draft" 1 \
		"unexpected --draft in argv: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B7: gh_create_pr leaves worker PRs non-draft" 0
fi
unset GH_ARGV_RECORD_FILE

# B8: explicit finalisation preference leaves interactive PRs non-draft.
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_pr_ready_override.log"
: >"$GH_ARGV_RECORD_FILE"
AIDEVOPS_PR_CREATE_READY=1 SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" >/dev/null 2>&1
if grep -qx '<--draft>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B8: AIDEVOPS_PR_CREATE_READY leaves interactive PR non-draft" 1 \
		"unexpected --draft in argv: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B8: AIDEVOPS_PR_CREATE_READY leaves interactive PR non-draft" 0
fi
unset AIDEVOPS_PR_CREATE_READY GH_ARGV_RECORD_FILE

# B9: conflicting caller origins are rejected before any PR create write.
reset_recorder
dual_origin_rc=0
gh_create_pr --repo o/r --title "t1: conflicting origins" --body "Resolves #1" \
	--label "origin:worker,origin:interactive" >/dev/null 2>&1 || dual_origin_rc=$?
if [[ "$dual_origin_rc" -eq 2 ]] && ! grep -q '^pr create ' "$GH_RECORD_FILE"; then
	print_result "B9: gh_create_pr rejects conflicting origins before create" 0
else
	print_result "B9: gh_create_pr rejects conflicting origins before create" 1 \
		"rc=${dual_origin_rc}; calls=$(tr '\n' ' ' <"$GH_RECORD_FILE")"
fi

# B10: recover an external-fork PR after native create fails a follow-up
# mutation. The wrapper must not create twice and must print the durable URL.
reset_recorder
export MOCK_PR_CREATE_MUTATION_FAILURE=1
export MOCK_RECOVERED_PR_URL="https://github.com/o/r/pull/42"
export MOCK_PR_READY_RC=0
export MOCK_ORIGIN_EXACT=0
partial_output=""
partial_rc=0
partial_output_file="${TEST_ROOT}/partial-output.txt"
(
	set -e
	gh_create_pr --repo o/r --head contributor:feature/recovery \
		--title "GH#30856: recover partial creation" --body "Resolves #30856" \
		>"$partial_output_file" 2>/dev/null
) || partial_rc=$?
partial_output=$(<"$partial_output_file")
create_count=$(grep -c '^pr create ' "$GH_RECORD_FILE" || true)
if [[ "$partial_rc" -eq 78 && "$partial_output" == "https://github.com/o/r/pull/42" &&
	"$create_count" -eq 1 ]] && grep -q '^pr ready 42 --repo o/r$' "$GH_RECORD_FILE"; then
	print_result "B10: durable external-fork PR recovery is idempotent and ready" 0
else
	print_result "B10: durable external-fork PR recovery is idempotent and ready" 1 \
		"rc=$partial_rc output=$partial_output creates=$create_count calls=$(cat "$GH_RECORD_FILE")"
fi
unset MOCK_PR_CREATE_MUTATION_FAILURE MOCK_RECOVERED_PR_URL MOCK_PR_READY_RC MOCK_ORIGIN_EXACT

# B11 (GH#41732): create rc 0 + origin in argv + deferred readback (75) -> rc 0,
# warning, and no redundant set_origin_label write.
reset_recorder
_b11_label_calls="${TEST_ROOT}/b11-set-origin.log"
: >"$_b11_label_calls"
_b11_saved_set_origin_label=$(declare -f set_origin_label)
set_origin_label() {
	printf 'set_origin_label %s\n' "$*" >>"$_b11_label_calls"
	return 0
}
_b11_err="${TEST_ROOT}/b11-err.txt"
b11_rc=0
MOCK_ORIGIN_RC=75 SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: deferred" --body "Resolves #1" \
	--label origin:worker >/dev/null 2>"$_b11_err" || b11_rc=$?
if [[ "$b11_rc" -eq 0 && ! -s "$_b11_label_calls" ]] &&
	grep -q 'provenance readback deferred by local GitHub pacing' "$_b11_err"; then
	print_result "B11: deferred readback after clean create returns 0 without label write" 0
else
	print_result "B11: deferred readback after clean create returns 0 without label write" 1 \
		"rc=$b11_rc writes=$(<"$_b11_label_calls") err=$(<"$_b11_err")"
fi

# B12: partial create (78 path) + deferred readback still returns 78 with the
# deferral reason.
reset_recorder
: >"$_b11_label_calls"
b12_rc=0
MOCK_PR_CREATE_MUTATION_FAILURE=1 MOCK_RECOVERED_PR_URL="https://github.com/o/r/pull/42" \
	MOCK_PR_READY_RC=0 MOCK_ORIGIN_RC=75 SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --head contributor:feature/recovery \
	--title "GH#30856: deferred partial" --body "Resolves #30856" \
	--label origin:worker >/dev/null 2>"$_b11_err" || b12_rc=$?
if [[ "$b12_rc" -eq 78 ]] &&
	grep -q 'origin label reconciliation failed: provenance readback deferred by local GitHub pacing' "$_b11_err"; then
	print_result "B12: partial create with deferred readback returns 78 with deferral reason" 0
else
	print_result "B12: partial create with deferred readback returns 78 with deferral reason" 1 \
		"rc=$b12_rc err=$(<"$_b11_err")"
fi

# B13: readback succeeds with a different origin -> reconcile write + 78 unchanged.
reset_recorder
: >"$_b11_label_calls"
b13_rc=0
MOCK_ORIGIN_RC=1 SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_pr --repo o/r --title "t1: mismatch" --body "Resolves #1" \
	--label origin:worker >/dev/null 2>"$_b11_err" || b13_rc=$?
if [[ "$b13_rc" -eq 78 && -s "$_b11_label_calls" ]]; then
	print_result "B13: readback mismatch still reconciles and returns 78" 0
else
	print_result "B13: readback mismatch still reconciles and returns 78" 1 \
		"rc=$b13_rc writes=$(<"$_b11_label_calls")"
fi
unset -f set_origin_label
eval "$_b11_saved_set_origin_label"

# ---------------------------------------------------------------------------
# Layer B': gh_create_issue defence-in-depth (mirrors PR tests)
# ---------------------------------------------------------------------------

# B'1: no caller origin → wrapper injects session origin
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_issue --repo o/r --title "t1: x" --body "y" >/dev/null 2>&1
n=$(count_origin_labels_in_log)
if [[ "$n" == "1" ]]; then
	print_result "B'1: gh_create_issue with no caller origin → exactly 1 label" 0
else
	print_result "B'1: gh_create_issue with no caller origin → exactly 1 label" 1 \
		"got $n labels in: $(tail -1 "$GH_RECORD_FILE")"
fi

# B'2: caller passes origin:worker while session is interactive → caller wins
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "t1: x" --body "y" \
	--label "origin:worker" >/dev/null 2>&1
n=$(count_origin_labels_in_log)
if [[ "$n" == "1" ]]; then
	last=$(tail -1 "$GH_RECORD_FILE")
	if [[ "$last" == *"origin:worker"* && "$last" != *"origin:interactive"* ]]; then
		print_result "B'2: gh_create_issue respects caller origin:worker (no dup)" 0
	else
		print_result "B'2: gh_create_issue respects caller origin:worker (no dup)" 1 \
			"caller intent overridden: $last"
	fi
else
	print_result "B'2: gh_create_issue respects caller origin:worker (no dup)" 1 \
		"got $n labels in: $(tail -1 "$GH_RECORD_FILE")"
fi

# B'3: no TODO-derived labels + explicit non-origin labels → no empty argv element
# Regression for GH#22056: "${_todo_label_args[@]+...}" on an empty array could emit
# "" when no TODO task ID was present, causing gh CLI error:
#   unknown argument ""; please quote all values that have spaces
# Fix: use explicit ${#arr[@]} -gt 0 checks before expansion (mirrors PR #22043).
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_issue_labels.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_issue --repo o/r --title "some title" --body "body" \
	--label "auto-dispatch" --label "tier:standard" --label "enhancement" \
	>/dev/null 2>&1
if grep -qx '<>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B'3: gh_create_issue no-TODO-labels passes no empty argv element" 1 \
		"empty argv element reached gh: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B'3: gh_create_issue no-TODO-labels passes no empty argv element" 0
fi
unset GH_ARGV_RECORD_FILE

# B'4: caller passes origin label + no TODO task ID → no empty argv element
# Second regression scenario from GH#22056: both _todo_label_args AND
# _origin_label_args empty when caller provides origin label and no TODO ID.
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_issue_origin.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "some title" --body "body" \
	--label "auto-dispatch" --label "tier:standard" --label "origin:worker" \
	>/dev/null 2>&1
if grep -qx '<>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B'4: gh_create_issue caller-origin+no-TODO passes no empty argv element" 1 \
		"empty argv element reached gh: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B'4: gh_create_issue caller-origin+no-TODO passes no empty argv element" 0
fi
unset GH_ARGV_RECORD_FILE

# B'5: caller origin must not leave an empty argv element before gh issue create.
# Regression for GH#22071: the guarded array expansion emitted "" when
# _origin_label_args was empty (caller supplied origin:interactive while session
# is origin:worker), causing gh to fail with: unknown argument "".
# Mirrors B'4 with reversed session/caller origin directions.
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_issue_calls.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:worker" \
	gh_create_issue --repo o/r --title "t1: x" --body "Issue body" \
	--label "origin:interactive" >/dev/null 2>&1
if grep -qx '<>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B'5: gh_create_issue caller origin passes no empty argv element" 1 \
		"empty argv element reached gh: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B'5: gh_create_issue caller origin passes no empty argv element" 0
fi
unset GH_ARGV_RECORD_FILE

# B'6: only --todo-task-id filtered out → no empty argv element
# Regression for shared-gh-wrappers-create.sh:203 where an empty filtered arg
# array could become a single "" argument after set --.
reset_recorder
export GH_ARGV_RECORD_FILE="${TEST_ROOT}/gh_argv_issue_todo_only.log"
: >"$GH_ARGV_RECORD_FILE"
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --todo-task-id t999 >/dev/null 2>&1
if grep -qx '<>' "$GH_ARGV_RECORD_FILE"; then
	print_result "B'6: gh_create_issue todo-only filter passes no empty argv element" 1 \
		"empty argv element reached gh: $(tr '\n' ' ' <"$GH_ARGV_RECORD_FILE")"
else
	print_result "B'6: gh_create_issue todo-only filter passes no empty argv element" 0
fi
unset GH_ARGV_RECORD_FILE

# B'7: no caller status → wrapper injects status:available with origin.
# Regression guard for pulse hygiene anomalies where gh_create_issue could
# create origin:interactive issues missing tier/auto-dispatch/status metadata.
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" >/dev/null 2>&1
status_n=$(count_status_labels_in_log)
last=$(tail -1 "$GH_RECORD_FILE")
if [[ "$status_n" == "1" && "$last" == *"status:available"* && "$last" == *"origin:interactive"* ]]; then
	print_result "B'7: gh_create_issue adds status:available with injected origin" 0
else
	print_result "B'7: gh_create_issue adds status:available with injected origin" 1 \
		"status_count=$status_n line: $last"
fi

# B'7a (GH#37993): long-lived non-task records get no derived status and no
# creator self-assignment, in separate-flag and comma-joined label forms.
_gh_wrapper_auto_assignee() { printf 'maintainer'; return 0; }
for non_task_labels in "persistent" "release-standing-policy" "release-approval-required,no-auto-dispatch"; do
	reset_recorder
	SESSION_ORIGIN_OVERRIDE="origin:interactive" \
		gh_create_issue --repo o/r --title "non-task record" --body "body" \
		--label "$non_task_labels" >/dev/null 2>&1
	status_n=$(count_status_labels_in_log)
	if [[ "$status_n" == "0" ]] && ! grep -q -- "--add-assignee" "$GH_RECORD_FILE"; then
		print_result "B'7a: gh_create_issue leaves non-task ${non_task_labels} without status or assignee" 0
	else
		print_result "B'7a: gh_create_issue leaves non-task ${non_task_labels} without status or assignee" 1 \
			"status_count=$status_n log: $(tr '\n' ' ' <"$GH_RECORD_FILE")"
	fi
done
# Control: an ordinary task still receives the creator assignment.
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "task" --body "body" >/dev/null 2>&1
if grep -q -- "--add-assignee maintainer" "$GH_RECORD_FILE"; then
	print_result "B'7a: gh_create_issue still self-assigns ordinary tasks" 0
else
	print_result "B'7a: gh_create_issue still self-assigns ordinary tasks" 1 \
		"log: $(tr '\n' ' ' <"$GH_RECORD_FILE")"
fi
_gh_wrapper_auto_assignee() { return 0; }

# B'8: caller status wins — wrapper must not concatenate an extra status label.
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" \
	--label "status:blocked,origin:interactive" >/dev/null 2>&1
status_n=$(count_status_labels_in_log)
last=$(tail -1 "$GH_RECORD_FILE")
if [[ "$status_n" == "1" && "$last" == *"status:blocked"* && "$last" != *"status:available"* ]]; then
	print_result "B'8: gh_create_issue preserves caller status without concatenation" 0
else
	print_result "B'8: gh_create_issue preserves caller status without concatenation" 1 \
		"status_count=$status_n line: $last"
fi

# B'8a: explicit queued status wins — this mirrors GH#20715's test fixture.
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "t2792: test-explicit-status-queued" --body "body" \
	--label "status:queued,origin:worker,auto-dispatch" >/dev/null 2>&1
status_n=$(count_status_labels_in_log)
last=$(tail -1 "$GH_RECORD_FILE")
if [[ "$status_n" == "1" && "$last" == *"status:queued"* && "$last" != *"status:available"* ]]; then
	print_result "B'8a: gh_create_issue preserves explicit status:queued" 0
else
	print_result "B'8a: gh_create_issue preserves explicit status:queued" 1 \
		"status_count=$status_n line: $last"
fi

# B'9: TODO-derived status wins — default status must inspect derived labels.
# Regression for GH#23581: gh_create_issue filtered --todo-task-id from argv,
# then checked only the filtered caller args for status labels. A status derived
# from TODO.md was appended later, so the wrapper also injected status:available.
reset_recorder
TEST_TODO_TASK_ID="t999" TEST_TODO_DERIVED_LABELS="status:queued,origin:worker" \
	SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "t999: advisory" --body "body" \
	--todo-task-id t999 >/dev/null 2>&1
status_n=$(count_status_labels_in_log)
last=$(tail -1 "$GH_RECORD_FILE")
if [[ "$status_n" == "1" && "$last" == *"status:queued"* && "$last" != *"status:available"* ]]; then
	print_result "B'9: gh_create_issue preserves TODO-derived status" 0
else
	print_result "B'9: gh_create_issue preserves TODO-derived status" 1 \
		"status_count=$status_n line: $last"
fi
unset TEST_TODO_TASK_ID TEST_TODO_DERIVED_LABELS

# B'10: derived status:available is provisioned on the target repo before the
# create call (GH#34003: a new repo failed with "status:available not found").
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" >/dev/null 2>&1
ensure_line=$(grep -n '^ensure-status o/r$' "$GH_RECORD_FILE" | cut -d: -f1)
create_line=$(grep -n '^issue create ' "$GH_RECORD_FILE" | cut -d: -f1)
if [[ -n "$ensure_line" && -n "$create_line" && "$ensure_line" -lt "$create_line" ]]; then
	print_result "B'10: gh_create_issue provisions derived status label before create" 0
else
	print_result "B'10: gh_create_issue provisions derived status label before create" 1 \
		"calls: $(tr '\n' ' ' <"$GH_RECORD_FILE")"
fi

# B'11: caller-supplied status → wrapper provisions nothing (never creates
# arbitrary caller labels).
reset_recorder
SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" \
	--label "status:blocked" >/dev/null 2>&1
if ! grep -q '^ensure-status ' "$GH_RECORD_FILE" && grep -q '^issue create ' "$GH_RECORD_FILE"; then
	print_result "B'11: caller status label skips derived-label provisioning" 0
else
	print_result "B'11: caller status label skips derived-label provisioning" 1 \
		"calls: $(tr '\n' ' ' <"$GH_RECORD_FILE")"
fi

# B'12: provisioning failure (e.g. no label-create permission) emits a bounded
# prerequisite diagnostic and attempts exactly one create — no retry/duplicate.
reset_recorder
provision_err="${TEST_ROOT}/provision-err.txt"
MOCK_ENSURE_STATUS_RC=1 SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" >/dev/null 2>"$provision_err"
create_count=$(grep -c '^issue create ' "$GH_RECORD_FILE" || true)
if [[ "$create_count" -eq 1 ]] && grep -q 'could not verify or provision canonical status:\* labels on o/r' "$provision_err"; then
	print_result "B'12: provisioning failure is diagnosed with one create attempt" 0
else
	print_result "B'12: provisioning failure is diagnosed with one create attempt" 1 \
		"creates=$create_count stderr=$(tr '\n' ' ' <"$provision_err")"
fi

# B'13..B'15 (GH#35954): external repos without label permission. A derived
# label is dropped only when provisioning failed AND an exact read confirms it
# is absent; a readable present label or caller-supplied labels are retained.
_status_labels_snapshot() {
	[[ "${MOCK_STATUS_SNAPSHOT_RC:-0}" == "0" ]] || return 1
	printf '%s' "${MOCK_STATUS_SNAPSHOT:-}"
	return 0
}
_gh_managed_label_names_snapshot() {
	printf '%s\n' "${MOCK_LABEL_NAMES:-}"
	return 0
}

reset_recorder
MOCK_ENSURE_STATUS_RC=1 MOCK_STATUS_SNAPSHOT="" SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" >/dev/null 2>&1
last=$(grep '^issue create ' "$GH_RECORD_FILE" | tail -1)
if [[ -n "$last" && "$last" != *"status:available"* ]]; then
	print_result "B'13: confirmed-absent derived status label is dropped" 0
else
	print_result "B'13: confirmed-absent derived status label is dropped" 1 "line: $last"
fi

reset_recorder
MOCK_ENSURE_STATUS_RC=1 MOCK_STATUS_SNAPSHOT=$'status:available\tC2E0C6\tTask is available for claiming' \
	SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" >/dev/null 2>&1
last=$(grep '^issue create ' "$GH_RECORD_FILE" | tail -1)
if [[ "$last" == *"status:available"* ]]; then
	print_result "B'14: present derived status label is retained after provisioning failure" 0
else
	print_result "B'14: present derived status label is retained after provisioning failure" 1 "line: $last"
fi

# B'14a: an unreadable inventory is not proof that the derived label is absent.
reset_recorder
MOCK_ENSURE_STATUS_RC=1 MOCK_STATUS_SNAPSHOT_RC=1 MOCK_STATUS_SNAPSHOT="" \
	SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" >/dev/null 2>&1
create_count=$(grep -c '^issue create ' "$GH_RECORD_FILE" || true)
last=$(grep '^issue create ' "$GH_RECORD_FILE" | tail -1)
if [[ "$create_count" -eq 1 && "$last" == *"status:available"* ]]; then
	print_result "B'14a: unreadable inventory retains derived status label with one create attempt" 0
else
	print_result "B'14a: unreadable inventory retains derived status label with one create attempt" 1 \
		"creates=$create_count line: $last"
fi

reset_recorder
_ORIGIN_LABELS_FAILED="o/r"
MOCK_ENSURE_STATUS_RC=1 MOCK_STATUS_SNAPSHOT="" MOCK_LABEL_NAMES="bug" \
	SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_issue --repo o/r --title "advisory" --body "body" --label "bug" >/dev/null 2>&1
last=$(grep '^issue create ' "$GH_RECORD_FILE" | tail -1)
if [[ -n "$last" && "$last" != *"origin:"* && "$last" != *"status:available"* && "$last" == *"--label bug"* ]]; then
	print_result "B'15: confirmed-absent derived origin label is dropped; caller label kept" 0
else
	print_result "B'15: confirmed-absent derived origin label is dropped; caller label kept" 1 "line: $last"
fi

# B'16 (GH#39054): gh_create_pr degrades like gh_create_issue. The exact-origin
# readback is forced to fail, so success proves provenance was deferred.
reset_recorder
pr_rc=0
pr_err=$(MOCK_LABEL_NAMES="bug" MOCK_ORIGIN_EXACT=0 SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" 2>&1 >/dev/null) || pr_rc=$?
last=$(grep '^pr create ' "$GH_RECORD_FILE" | tail -1)
if [[ "$pr_rc" -eq 0 && -n "$last" && "$last" != *"origin:"* && "$pr_err" == *"gh_create_pr: origin:interactive is absent"* ]]; then
	print_result "B'16: gh_create_pr drops confirmed-absent derived origin and exits 0" 0
else
	print_result "B'16: gh_create_pr drops confirmed-absent derived origin and exits 0" 1 \
		"rc=$pr_rc line: $last stderr: $(printf '%s' "$pr_err" | tr '\n' ' ')"
fi

# B'17: a caller-supplied origin is never dropped, even when provisioning failed.
reset_recorder
MOCK_LABEL_NAMES="bug" SESSION_ORIGIN_OVERRIDE="origin:interactive" \
	gh_create_pr --repo o/r --title "t1: x" --body "Resolves #1" --label origin:worker >/dev/null 2>&1
last=$(grep '^pr create ' "$GH_RECORD_FILE" | tail -1)
if [[ "$last" == *"origin:worker"* ]]; then
	print_result "B'17: gh_create_pr keeps caller-supplied origin after provisioning failure" 0
else
	print_result "B'17: gh_create_pr keeps caller-supplied origin after provisioning failure" 1 "line: $last"
fi
_ORIGIN_LABELS_FAILED=""
unset -f _status_labels_snapshot _gh_managed_label_names_snapshot

# ---------------------------------------------------------------------------
# Layer C: structural checks on full-loop-helper-commit.sh
# ---------------------------------------------------------------------------

# C1: _create_pr no longer passes --label "$origin_label" itself
# (gh_create_pr is the single origin-label injection point)
COMMIT_HELPER="${TEST_SCRIPTS_DIR}/full-loop-helper-commit.sh"
if [[ -f "$COMMIT_HELPER" ]]; then
	# shellcheck disable=SC2016  # single-quoted regex pattern; $origin_label is literal
	if ! grep -E '^\s*local -a pr_cmd=\(.*--label "?\$origin_label"?' "$COMMIT_HELPER" >/dev/null; then
		print_result "C1: _create_pr does not pass --label \$origin_label to gh_create_pr" 0
	else
		print_result "C1: _create_pr does not pass --label \$origin_label to gh_create_pr" 1 \
			"redundant --label \$origin_label still in pr_cmd"
	fi
else
	print_result "C1: _create_pr structural check (file present)" 1 "$COMMIT_HELPER missing"
fi

# C2: full-loop-helper.sh uses session_origin_label (not a hand-rolled
# env-var check) for its origin label
LOOP_HELPER="${TEST_SCRIPTS_DIR}/full-loop-helper.sh"
if [[ -f "$LOOP_HELPER" ]]; then
	if grep -E '^\s*origin_label=\$\(session_origin_label\)' "$LOOP_HELPER" >/dev/null; then
		print_result "C2: full-loop-helper.sh uses session_origin_label() (env-var unify)" 0
	else
		print_result "C2: full-loop-helper.sh uses session_origin_label() (env-var unify)" 1 \
			"hand-rolled origin detection still present"
	fi
else
	print_result "C2: full-loop-helper.sh structural check (file present)" 1 "$LOOP_HELPER missing"
fi

# C3: full-loop-helper.sh does NOT carry the legacy hand-rolled HEADLESS check
# (anchor: a literal `if [[ "${HEADLESS:-0}" == "1"` near origin_label assignment)
if [[ -f "$LOOP_HELPER" ]]; then
	if ! grep -E '^\s*if \[\[ "\$\{HEADLESS:-0\}" == "1"' "$LOOP_HELPER" >/dev/null; then
		print_result "C3: full-loop-helper.sh has no legacy HEADLESS=1 hand-rolled check" 0
	else
		print_result "C3: full-loop-helper.sh has no legacy HEADLESS=1 hand-rolled check" 1 \
			"legacy hand-rolled check still present"
	fi
fi

# ---------------------------------------------------------------------------
# Layer D: set_origin_label REST recovery after any GraphQL edit failure
# ---------------------------------------------------------------------------

ensure_origin_labels_exist() { return 0; }
_rest_should_fallback() { return 1; }
_gh_with_timeout() {
	local operation="$1"
	shift
	printf '%s %s\n' "$operation" "$*" >>"$GH_RECORD_FILE"
	if [[ "$*" == "gh pr edit "* ]]; then
		printf 'GraphQL: Something went wrong while executing your query\n' >&2
		return 1
	fi
	return 0
}

reset_recorder
if set_origin_label 28029 owner/repo worker --pr >/dev/null 2>&1 &&
	grep -q 'gh api -X POST /repos/owner/repo/issues/28029/labels' "$GH_RECORD_FILE"; then
	print_result "D1: set_origin_label uses REST after non-rate-limit GraphQL failure" 0
else
	print_result "D1: set_origin_label uses REST after non-rate-limit GraphQL failure" 1 \
		"calls: $(tr '\n' ' ' <"$GH_RECORD_FILE")"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

printf '\n%d tests run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
