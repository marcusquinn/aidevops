#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-issue-reconcile.sh — t2005 regression guard.
#
# Asserts the Phase 12 split of normalize_active_issue_assignments works
# correctly by testing the three extracted helpers independently:
#
#   1. _normalize_reassign_self assigns runner to orphaned active issues
#      (status:queued/in-progress, no assignee) and skips issues already
#      claimed by another runner (dedup guard).
#
#   2. _normalize_clear_status_labels calls gh with the correct flags to
#      remove assignee + active labels and add status:available.
#
#   3. _normalize_unassign_stale skips issues whose local worker log was
#      recently written (active worker guard).
#
# Pattern mirrors test-parent-task-guard.sh: stub gh, source the module,
# call helpers directly, assert outcomes.
#
# NOTE: not using `set -e` intentionally — negative assertions rely on
# capturing non-zero exits. Each assertion explicitly captures exit codes.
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

# =============================================================================
# Environment setup
# =============================================================================
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/supervisor"

# Minimal constants required by pulse-issue-reconcile.sh function calls
export LOGFILE="/dev/null"
export PULSE_QUEUED_SCAN_LIMIT=50
export WORKER_MAX_RUNTIME=10800

# Minimal repos.json with one pulse-enabled repo
export REPOS_JSON="${TEST_ROOT}/repos.json"
cat >"$REPOS_JSON" <<'EOF'
{"initialized_repos":[{"slug":"owner/testrepo","path":"/tmp/testrepo","pulse":true,"local_only":false}],"git_parent_dirs":[]}
EOF

# Stub directory — prepended to PATH
STUB_DIR="${TEST_ROOT}/bin"
mkdir -p "$STUB_DIR"
export PATH="${STUB_DIR}:${PATH}"
cat >"${STUB_DIR}/gh" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

# =============================================================================
# Source the module under test
# =============================================================================
# t2033: pulse-issue-reconcile.sh uses set_issue_status from shared-constants.sh.
# Source shared-constants first so the helper is defined, matching the
# pulse-wrapper.sh orchestrator sourcing order.
# shellcheck source=/dev/null
source "${TEST_SCRIPTS_DIR}/shared-constants.sh" >/dev/null 2>&1
# pulse-issue-reconcile.sh has an include guard; clear it so we can source
# it directly without the full pulse-wrapper.sh bootstrap.
unset _PULSE_ISSUE_RECONCILE_LOADED
# shellcheck source=/dev/null
source "${TEST_SCRIPTS_DIR}/pulse-issue-reconcile.sh" >/dev/null 2>&1
set +e

# Keep this unit test independent of shared cooldown/rate-limit state. The
# production wrapper is covered separately; here each rewritten gh stub must
# receive the command directly.
_gh_with_timeout() {
	local op_class="$1"
	shift
	[[ -n "$op_class" ]] || return 1
	"$@"
	return $?
}
gh() {
	command "${STUB_DIR}/gh" "$@"
	return $?
}
# GH#39584: the bare-unassign branch uses the audited wrapper. Audit snapshots
# and privacy guards are covered by their own suites; forward to the gh stub.
gh_issue_edit_safe() {
	gh issue edit "$@"
	return $?
}
gh_issue_list() {
	gh issue list "$@"
	return $?
}
repo_allows_pulse_write_actions() {
	local repo_slug="$1"
	[[ "$repo_slug" == "owner/testrepo" ]]
	return $?
}
# set_issue_status fails closed when the repo status-label contract cannot be
# verified; the gh stubs here do not answer label lookups, so stub the check.
ensure_status_labels_exist() {
	local repo_slug="${1:-}"
	[[ -n "$repo_slug" || -z "$repo_slug" ]]
	return 0
}
# The stale-reset guard fails closed when authoritative open-PR linkage cannot
# be read; the gh stubs do not model that lookup, so report "no linked open PR".
_normalize_stale_find_open_pr() {
	local issue_number="${1:-}"
	[[ -n "$issue_number" || -z "$issue_number" ]]
	return 0
}

# =============================================================================
# Part 1 — _normalize_reassign_self: self-assigns orphaned active issues
# =============================================================================
# Stub gh:
#   - issue list → one issue (#42) with status:queued, no assignees
#   - api user   → runner_user = "testrunner"
#   - issue edit → record args
GH_EDIT_ARGS_FILE="${TEST_ROOT}/gh_edit_args"
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "api" && "\$2" == "user" ]]; then
    echo '{"login":"testrunner"}'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":42,"assignees":[],"labels":[{"name":"status:queued"},{"name":"tier:standard"}]}]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

# No dedup helper available (path won't exist) → assignment proceeds unconditionally
OLD_PATH="$PATH"
export PATH="${STUB_DIR}:${PATH}"

rm -f "$GH_EDIT_ARGS_FILE"
_normalize_reassign_self "testrunner" "$REPOS_JSON" "/nonexistent/dispatch-dedup-helper.sh"

if [[ -f "$GH_EDIT_ARGS_FILE" ]] && grep -q -- "--add-assignee testrunner" "$GH_EDIT_ARGS_FILE"; then
	print_result "_normalize_reassign_self assigns runner to orphaned active issue" 0
else
	print_result "_normalize_reassign_self assigns runner to orphaned active issue" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null || echo 'file missing'))"
fi

# =============================================================================
# Part 2 — _normalize_reassign_self: skips issues claimed by another runner
# =============================================================================
# Stub dedup helper that claims the issue is already assigned (exit 0 = blocked)
DEDUP_STUB="${TEST_ROOT}/dedup-dedup-helper.sh"
cat >"$DEDUP_STUB" <<'STUB'
#!/usr/bin/env bash
# Simulate: another runner already owns this issue
echo "ASSIGNED:otherrunner"
exit 0
STUB
chmod +x "$DEDUP_STUB"

rm -f "$GH_EDIT_ARGS_FILE"
_normalize_reassign_self "testrunner" "$REPOS_JSON" "$DEDUP_STUB"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "--add-assignee testrunner" "$GH_EDIT_ARGS_FILE"; then
	print_result "_normalize_reassign_self skips issue already claimed by another runner" 0
else
	print_result "_normalize_reassign_self skips issue already claimed by another runner" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null))"
fi

# =============================================================================
# Part 2b — origin:interactive + status:in-progress, no assignee, no stamp:
# reassign_self must not assign it (avoids assign/unassign churn).
# =============================================================================
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":43,"assignees":[],"labels":[{"name":"origin:interactive"},{"name":"status:in-progress"}]}]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"
rm -f "${HOME}/.aidevops/.agent-workspace/interactive-claims/owner-testrepo-43.json"
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_reassign_self "testrunner" "$REPOS_JSON" "/nonexistent/dispatch-dedup-helper.sh"
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "--add-assignee" "$GH_EDIT_ARGS_FILE"; then
	print_result "_normalize_reassign_self skips stampless origin:interactive issue" 0
else
	print_result "_normalize_reassign_self skips stampless origin:interactive issue" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null))"
fi

# Stampless aged release of an in-progress issue resets it to available.
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":43,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
if [[ -f "$GH_EDIT_ARGS_FILE" ]] && grep -q -- "--add-label status:available" "$GH_EDIT_ARGS_FILE"; then
	print_result "stampless release resets in-progress issue to status:available" 0
else
	print_result "stampless release resets in-progress issue to status:available" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null || echo 'file missing'))"
fi

# Stampless aged release of a claimed issue resets it to available (GH#39584).
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":44,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:claimed"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
if [[ -f "$GH_EDIT_ARGS_FILE" ]] && grep -q -- "--add-label status:available" "$GH_EDIT_ARGS_FILE" &&
	grep -q -- "--remove-label status:claimed" "$GH_EDIT_ARGS_FILE" &&
	grep -q -- "--remove-assignee testrunner" "$GH_EDIT_ARGS_FILE"; then
	print_result "stampless release resets claimed issue to status:available (GH#39584)" 0
else
	print_result "stampless release resets claimed issue to status:available (GH#39584)" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null || echo 'file missing'))"
fi

# GH#41190: a live pulse-dispatched worker owns a stampless in-progress issue.
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":45,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
has_worker_for_repo_issue() {
	local issue_number="$1" repo_slug="$2"
	[[ "$issue_number" == "45" && "$repo_slug" == "owner/testrepo" ]]
	return $?
}
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
unset -f has_worker_for_repo_issue
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#41190: stampless release skips issue with a live headless worker" 0
else
	print_result "GH#41190: stampless release skips issue with a live headless worker" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi

# GH#41190: a live trusted dispatch lease owns the issue (worker on another device).
LEASE_EXPIRES=$(($(date +%s) + 3600))
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":46,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[{"id":1,"created_at":"2026-12-03T02:10:00Z","author_association":"OWNER","user":{"login":"testrunner"},"body":"DISPATCH_LEASE phase=ready lease_token=tok1 expires_at=${LEASE_EXPIRES}"}]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#41190: stampless release skips issue with a live dispatch lease" 0
else
	print_result "GH#41190: stampless release skips issue with a live dispatch lease" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi


# GH#43338: manual-hold labels and unexpired interactive leases protect assignees.

cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":47,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"},{"name":"no-auto-dispatch"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#43338: stampless release skips no-auto-dispatch issue" 0
else
	print_result "GH#43338: stampless release skips no-auto-dispatch issue" 1 "(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>&1))"
fi

cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":47,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"},{"name":"hold-for-review"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#43338: stampless release skips hold-for-review issue" 0
else
	print_result "GH#43338: stampless release skips hold-for-review issue" 1 "(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>&1))"
fi

cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":47,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"},{"name":"parent-task"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$(date +%s)" "86400"
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#43338: stampless release skips parent-task issue" 0
else
	print_result "GH#43338: stampless release skips parent-task issue" 1 "(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>&1))"
fi

cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":48,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[{"id":1,"created_at":"2026-12-03T02:10:00Z","author_association":"OWNER","user":{"login":"testrunner"},"body":"<!-- aidevops-interactive-claim/v1 --> host (transition=acquire session=s acquired_at=2026-12-03T02:10:00Z lease_until=2026-12-03T08:00:00Z)"},{"id":2,"created_at":"2026-12-03T03:00:00Z","user":{"login":"testrunner"},"body":"Do not emit CLAIM_RELEASED or transition=release yet."}]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
lease_now_epoch=1796277600 # 2026-12-03T06:00:00Z
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$lease_now_epoch" "86400"
if [[ ! -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#43338: stampless release skips unexpired interactive lease" 0
else
	print_result "GH#43338: stampless release skips unexpired interactive lease" 1 "(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>&1))"
fi

cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":49,"updatedAt":"2020-01-01T00:00:00Z","labels":[{"name":"origin:interactive"},{"name":"status:in-progress"}]}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[{"id":1,"created_at":"2026-12-03T02:10:00Z","author_association":"OWNER","user":{"login":"testrunner"},"body":"<!-- aidevops-interactive-claim/v1 --> host (transition=acquire session=s acquired_at=2026-12-03T02:10:00Z lease_until=2026-12-03T04:00:00Z)"}]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$lease_now_epoch" "86400"
if [[ -f "$GH_EDIT_ARGS_FILE" ]]; then
	print_result "GH#43338: stampless release still releases expired interactive lease" 0
else
	print_result "GH#43338: stampless release still releases expired interactive lease" 1 "(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>&1))"
fi

# =============================================================================
# Part 3 — _normalize_clear_status_labels: emits correct gh flags
# =============================================================================
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_clear_status_labels "99" "owner/testrepo" "testrunner"

if [[ -f "$GH_EDIT_ARGS_FILE" ]]; then
	EDIT_ARGS=$(cat "$GH_EDIT_ARGS_FILE")
	if grep -q -- "--remove-assignee testrunner" <<<"$EDIT_ARGS" &&
		grep -q -- "--remove-label status:queued" <<<"$EDIT_ARGS" &&
		grep -q -- "--add-label status:available" <<<"$EDIT_ARGS"; then
		print_result "_normalize_clear_status_labels calls gh with correct flags" 0
	else
		print_result "_normalize_clear_status_labels calls gh with correct flags" 1 \
			"(got: '$EDIT_ARGS')"
	fi
else
	print_result "_normalize_clear_status_labels calls gh with correct flags" 1 \
		"(gh was not called — edit args file missing)"
fi

# =============================================================================
# Part 4 — _normalize_unassign_stale: active log file guards against reset
# =============================================================================
# Stub gh issue list (stale candidate) and gh api (dispatch comment has no PID)
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    # Issue #77: assigned to testrunner, status:queued, updated 2h ago
    echo '[{"number":77,"labels":[{"name":"status:queued"}],"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    # No dispatch comment found
    echo '[]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

# Create a worker log with current timestamp (active guard should fire: < 600s old)
WORKER_LOG=$(aidevops_pulse_worker_log_path "owner/testrepo" "77")
touch "$WORKER_LOG"

rm -f "$GH_EDIT_ARGS_FILE"
NOW_EPOCH=$(date +%s)
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH" "10800"

rm -f "$WORKER_LOG"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "--remove-assignee testrunner" "$GH_EDIT_ARGS_FILE"; then
	print_result "_normalize_unassign_stale skips issue with recently-written worker log" 0
else
	print_result "_normalize_unassign_stale skips issue with recently-written worker log" 1 \
		"(should not have reset — log was fresh but edit was called)"
fi

# =============================================================================
# Part 5 (t2148) — _normalize_unassign_stampless_interactive:
# Positive case: origin:interactive + assigned + no stamp + updated >24h ago
# → should call `gh issue edit --remove-assignee`.
# =============================================================================
# Reset gh stub to emit a stampless-interactive candidate (#555) updated long
# ago. The helper filters on `updatedAt < (now - threshold)` server-side via jq.
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":555,"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[[]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

# Ensure no stamp exists for #555 in the stamp dir convention used by the helper
STAMP_DIR="${HOME}/.aidevops/.agent-workspace/interactive-claims"
mkdir -p "$STAMP_DIR"
rm -f "${STAMP_DIR}/owner-testrepo-555.json"

# The pause operation sets both fields false; cleanup must remain registered-scope.
jq '(.initialized_repos[0].maintenance, .initialized_repos[0].pulse) = (false, false)' \
	"$REPOS_JSON" >"${REPOS_JSON}.tmp" && mv "${REPOS_JSON}.tmp" "$REPOS_JSON"

rm -f "$GH_EDIT_ARGS_FILE"
NOW_EPOCH_P5=$(date +%s)
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$NOW_EPOCH_P5" "86400"

if [[ -f "$GH_EDIT_ARGS_FILE" ]] && grep -q -- "--remove-assignee testrunner" "$GH_EDIT_ARGS_FILE" &&
	grep -q -- "issue edit 555" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2148: _normalize_unassign_stampless_interactive unassigns stampless claim >24h old" 0
else
	print_result "t2148: _normalize_unassign_stampless_interactive unassigns stampless claim >24h old" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null || echo 'file missing'))"
fi

# =============================================================================
# Part 6 (t2148) — negative case: stamp present → do NOT unassign.
# The stamp indicates a genuine interactive session owns the claim; scan-stale
# Phase 1 handles these via dead-PID + missing-worktree detection.
# =============================================================================
# Write a stamp for #555 using the flattened slug convention
jq -n '{
	issue: 555, slug: "owner/testrepo", worktree_path: "/tmp/wt",
	claimed_at: "2026-01-01T00:00:00Z", pid: 1, hostname: "h", user: "testrunner"
}' >"${STAMP_DIR}/owner-testrepo-555.json"

rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$NOW_EPOCH_P5" "86400"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "--remove-assignee testrunner" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2148: stampless auto-recovery skips issues with a stamp file" 0
else
	print_result "t2148: stampless auto-recovery skips issues with a stamp file" 1 \
		"(should not have unassigned — stamp exists but gh edit was called)"
fi

# =============================================================================
# Part 6b (GH#28211) — the coordinator invokes the bounded direct stamp reaper
# before repos.json or GitHub issue-discovery gates.
# =============================================================================
DEAD_STAMP_HELPER_LOG="${TEST_ROOT}/dead-stamp-helper.log"
DEAD_STAMP_HELPER="${STUB_DIR}/interactive-session-helper.sh"
cat >"$DEAD_STAMP_HELPER" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${DEAD_STAMP_HELPER_LOG}"
exit 0
STUB
chmod +x "$DEAD_STAMP_HELPER"

ORIGINAL_REPOS_JSON="$REPOS_JSON"
ORIGINAL_PIR_SCRIPT_DIR="$_PIR_SCRIPT_DIR"
ORIGINAL_SCRIPT_DIR="${SCRIPT_DIR:-}"
export REPOS_JSON="${TEST_ROOT}/missing-repos.json"
_PIR_SCRIPT_DIR="$STUB_DIR"
unset SCRIPT_DIR AIDEVOPS_INTERACTIVE_SESSION_HELPER
rm -f "$DEAD_STAMP_HELPER_LOG"
normalize_active_issue_assignments

REAPER_CALL_COUNT=$(grep -c '^reap-dead-stamps$' "$DEAD_STAMP_HELPER_LOG" 2>/dev/null || true)
if [[ "$REAPER_CALL_COUNT" -eq 1 ]]; then
	print_result "GH#28211: coordinator directly reaps stamps once without repos.json discovery" 0
else
	print_result "GH#28211: coordinator directly reaps stamps once without repos.json discovery" 1 \
		"(helper log: $(cat "$DEAD_STAMP_HELPER_LOG" 2>/dev/null || echo 'file missing'))"
fi
export REPOS_JSON="$ORIGINAL_REPOS_JSON"
_PIR_SCRIPT_DIR="$ORIGINAL_PIR_SCRIPT_DIR"
if [[ -n "$ORIGINAL_SCRIPT_DIR" ]]; then
	SCRIPT_DIR="$ORIGINAL_SCRIPT_DIR"
else
	unset SCRIPT_DIR
fi

# Clean up
rm -f "${STAMP_DIR}/owner-testrepo-555.json"

# =============================================================================
# Part 7 (t2148) — age-threshold guard: recently-updated issues are not touched
# even when no stamp exists, to protect work just begun.
# =============================================================================
# Override stub to return a RECENT updatedAt (now, so it's younger than threshold)
RECENT_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo "[{\"number\":556,\"updatedAt\":\"${RECENT_ISO}\"}]"
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stampless_interactive "testrunner" "$REPOS_JSON" "$NOW_EPOCH_P5" "86400"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "issue edit 556" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2148: stampless auto-recovery respects age threshold (recent → skip)" 0
else
	print_result "t2148: stampless auto-recovery respects age threshold (recent → skip)" 1 \
		"(issue 556 was too recent but was unassigned anyway)"
fi

# =============================================================================
# Part 8 (t2372) — _normalize_unassign_stale: default threshold (600s) resets
# an issue whose updatedAt is older than the cutoff.
#
# Stubs:
#   gh issue list  → one candidate (#12301) with a fixed updatedAt of
#                    2020-01-01T00:00:00Z (epoch 1577836800).
#   gh api ...     → [] (no dispatch comment, so inner skip check 2 is inert).
#
# Harness:
#   now_epoch = 1577836800 + 900  (makes the issue appear 15 min "old")
#   default STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS = 600 (10 min)
#   → cutoff = 1577837700 - 600 = 1577837100; updatedAt < cutoff → INCLUDED.
#   No worker log exists → inner skip check 3 is inert.
#   High issue number (12301) → pgrep pattern won't match local processes.
#
# Expected: _normalize_clear_status_labels is invoked, emitting
# `gh issue edit 12301 ... --remove-assignee testrunner`.
# =============================================================================
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":12301,"labels":[{"name":"status:queued"}],"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    echo '[]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

# Guarantee no worker log exists for #12301 so inner skip check 3 is inert.
rm -f "/tmp/pulse-owner-testrepo-12301.log"

rm -f "$GH_EDIT_ARGS_FILE"
unset STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS
NOW_EPOCH_15MIN=1577837700  # 2020-01-01T00:00:00Z + 900s
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_15MIN" "10800"

if [[ -f "$GH_EDIT_ARGS_FILE" ]] &&
	grep -q -- "--remove-assignee testrunner" "$GH_EDIT_ARGS_FILE" &&
	grep -q -- "issue edit 12301" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2372: default 600s threshold resets issue with updatedAt 15 min ago" 0
else
	print_result "t2372: default 600s threshold resets issue with updatedAt 15 min ago" 1 \
		"(edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null || echo 'file missing'))"
fi

# =============================================================================
# Part 9 (t2372) — _normalize_unassign_stale: default threshold (600s) skips
# an issue whose updatedAt is newer than the cutoff.
#
# Same stub output, but now_epoch = updatedAt + 300s, so the issue is 5 min
# "old" — younger than the 10 min default cutoff. The jq filter excludes it
# server-side; _normalize_clear_status_labels is never invoked.
# =============================================================================
rm -f "$GH_EDIT_ARGS_FILE"
unset STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS
NOW_EPOCH_5MIN=1577837100  # 2020-01-01T00:00:00Z + 300s
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_5MIN" "10800"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "issue edit 12301" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2372: default 600s threshold skips issue with updatedAt 5 min ago" 0
else
	print_result "t2372: default 600s threshold skips issue with updatedAt 5 min ago" 1 \
		"(issue was too young but was reset anyway; edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi

# =============================================================================
# Part 10 (t2372) — STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS env var override:
# with threshold set to 1800s (30 min), a 15-min-old issue is now younger
# than the cutoff and should NOT be reset. Proves the env hook works.
# =============================================================================
rm -f "$GH_EDIT_ARGS_FILE"
export STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS=1800
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_15MIN" "10800"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "issue edit 12301" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2372: STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS=1800 excludes 15-min-old issue" 0
else
	print_result "t2372: STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS=1800 excludes 15-min-old issue" 1 \
		"(override set but issue was still reset; edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi
unset STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS

# =============================================================================
# Part 11 (t2375) — Cross-machine dispatch (runner != self_login) fresh:
# reset MUST be skipped even when PID=1 (init, guaranteed to be running
# locally). This is the PID-collision protection — without t2375 the old
# code would have checked `ps -p 1` (succeeds), exited the cross-runner
# branch, fallen through to Check 3 (no local log), and fired the reset.
#
# Stubs:
#   gh issue list → stale candidate #12377 (status:queued, old updatedAt)
#   gh api        → dispatch info pid=1, runner=other-machine,
#                    comment_ts=2020-01-01T00:10:00Z (5 min before now)
#
# Harness:
#   now_epoch = NOW_EPOCH_15MIN = 1577837700 (2020-01-01T00:15:00Z)
#   cross_runner_max_runtime = 10800 (3h)
#   comment age = 300s, well under WORKER_MAX_RUNTIME → PROTECT.
#
# Expected: _normalize_clear_status_labels is NOT invoked for #12377.
# =============================================================================
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":12377,"labels":[{"name":"status:queued"}],"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    # GH#39993: slurped comment pages, as gh api --paginate --slurp returns.
    printf '%s\n' '[[{"created_at":"2020-01-01T00:10:00Z","body":"Dispatching worker (deterministic).\n- **Worker PID**: 1\n- **Runner**: other-machine"}]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

rm -f "/tmp/pulse-owner-testrepo-12377.log"
rm -f "$GH_EDIT_ARGS_FILE"
unset STALE_REASSIGN_UPDATED_THRESHOLD_SECONDS
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_15MIN" "10800"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "issue edit 12377" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2375: cross-machine worker (runner=other-machine, fresh) skipped despite PID collision (PID=1)" 0
else
	print_result "t2375: cross-machine worker (runner=other-machine, fresh) skipped despite PID collision (PID=1)" 1 \
		"(expected skip; reset fired; edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi

# =============================================================================
# Part 12 (t2375) — Cross-machine dispatch (runner != self_login) expired:
# comment age >= WORKER_MAX_RUNTIME → reset fires. Confirms time-based
# expiry still works for cross-machine dispatches beyond their normal
# runtime envelope.
#
# Stubs: same as Part 11 but comment_ts=2019-12-31T20:00:00Z (4h ago).
# =============================================================================
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":12378,"labels":[{"name":"status:queued"}],"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    printf '%s\n' '[[{"created_at":"2019-12-31T20:00:00Z","body":"Dispatching worker (deterministic).\n- **Worker PID**: 1\n- **Runner**: other-machine"}]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

rm -f "/tmp/pulse-owner-testrepo-12378.log"
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_15MIN" "10800"

if [[ -f "$GH_EDIT_ARGS_FILE" ]] &&
	grep -q -- "--remove-assignee testrunner" "$GH_EDIT_ARGS_FILE" &&
	grep -q -- "issue edit 12378" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2375: cross-machine worker (runner=other-machine, 4h-old) reset (WORKER_MAX_RUNTIME expiry)" 0
else
	print_result "t2375: cross-machine worker (runner=other-machine, 4h-old) reset (WORKER_MAX_RUNTIME expiry)" 1 \
		"(expected reset; edit args: $(cat "$GH_EDIT_ARGS_FILE" 2>/dev/null || echo 'file missing'))"
fi

# =============================================================================
# Part 13 (t2375) — Legacy dispatch (runner empty, PID present):
# fail-CLOSED. We cannot verify ownership, so skip reset rather than
# potentially steal a live cross-machine worker's assignment. This
# protects us during the rollout window before all active dispatch
# comments carry the **Runner** field.
#
# Stubs: gh api emits PID=12345 with empty runner line.
# =============================================================================
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":12379,"labels":[{"name":"status:queued"}],"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    # Legacy dispatch comment — PID present, Runner field absent.
    printf '%s\n' '[[{"created_at":"2020-01-01T00:10:00Z","body":"Dispatching worker (deterministic).\n- **Worker PID**: 12345"}]]'
    exit 0
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

rm -f "/tmp/pulse-owner-testrepo-12379.log"
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_15MIN" "10800"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "issue edit 12379" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2375: legacy dispatch (no Runner line) fail-closed — skipped" 0
else
	print_result "t2375: legacy dispatch (no Runner line) fail-closed — skipped" 1 \
		"(expected skip; reset fired; edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi

# =============================================================================
# Part 14 (t2375) — gh api failure: fail-CLOSED (skip reset).
# Mirrors the reactive-path stance in dispatch-dedup-stale.sh:401-405.
# A transient gh api failure is NOT evidence of staleness — keep the
# existing assignment protected for this pulse cycle.
#
# Stubs: gh api exits non-zero.
# =============================================================================
cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "issue" && "\$2" == "list" ]]; then
    echo '[{"number":12380,"labels":[{"name":"status:queued"}],"updatedAt":"2020-01-01T00:00:00Z"}]'
    exit 0
fi
if [[ "\$1" == "api" ]]; then
    # Simulate gh api failure (rate limit, network, auth etc.)
    exit 1
fi
if [[ "\$1" == "issue" && "\$2" == "edit" ]]; then
    echo "\$*" >> "${GH_EDIT_ARGS_FILE}"
    exit 0
fi
exit 1
STUB
chmod +x "${STUB_DIR}/gh"

rm -f "/tmp/pulse-owner-testrepo-12380.log"
rm -f "$GH_EDIT_ARGS_FILE"
_normalize_unassign_stale "testrunner" "$REPOS_JSON" "$NOW_EPOCH_15MIN" "10800"

if [[ ! -f "$GH_EDIT_ARGS_FILE" ]] || ! grep -q -- "issue edit 12380" "$GH_EDIT_ARGS_FILE"; then
	print_result "t2375: gh api failure fail-closed — skipped" 0
else
	print_result "t2375: gh api failure fail-closed — skipped" 1 \
		"(expected skip; reset fired despite gh api error; edit args: $(cat "$GH_EDIT_ARGS_FILE"))"
fi

export PATH="$OLD_PATH"

# =============================================================================
# Pass rotation — a stage timeout inside one pass must not starve the others.
# Before the fix the watchdog killed every cycle inside Pass 1, so the stale,
# stampless and label-invariant passes never ran.
# =============================================================================
PASS_LOG="${TEST_ROOT}/normalize-pass-order.log"
PASS_STATE_DIR="${HOME}/.aidevops/cache/normalize-pass-started"
rm -rf "$PASS_STATE_DIR" "$PASS_LOG"
run_normalize_with_kill_in() {
	local kill_pass="$1"
	(
		gh() {
			[[ "$1 $2" == "api user" ]] || return 1
			printf 'testrunner\n'
			return 0
		}
		_normalize_reap_dead_stamps() { return 0; }
		record_pass() {
			printf '%s ' "$1" >>"$PASS_LOG"
			# Simulate the stage watchdog killing the whole stage mid-pass.
			[[ "$1" != "$kill_pass" ]] || exit 0
			return 0
		}
		_normalize_reassign_self() { record_pass reassign_self; return 0; }
		_normalize_unassign_stale() { record_pass unassign_stale; return 0; }
		_normalize_unassign_available_stale() { record_pass unassign_available_stale; return 0; }
		_normalize_unassign_stampless_interactive() { record_pass unassign_stampless_interactive; return 0; }
		_normalize_label_invariants() { record_pass label_invariants; return 0; }
		normalize_active_issue_assignments
	)
	printf '| ' >>"$PASS_LOG"
	return 0
}
run_normalize_with_kill_in reassign_self
run_normalize_with_kill_in unassign_stale
run_normalize_with_kill_in none
EXPECTED_PASS_LOG="reassign_self | unassign_stale | unassign_available_stale unassign_stampless_interactive label_invariants reassign_self unassign_stale | "
if [[ "$(cat "$PASS_LOG" 2>/dev/null)" == "$EXPECTED_PASS_LOG" ]]; then
	print_result "normalize passes rotate after a stage timeout instead of starving later passes" 0
else
	print_result "normalize passes rotate after a stage timeout instead of starving later passes" 1 \
		"(order: $(cat "$PASS_LOG" 2>/dev/null))"
fi

# A future-dated start stamp (clock skew) never pushes a pass to the back.
printf '%s\n' "$(($(date +%s) + 3600))" >"${PASS_STATE_DIR}/label_invariants"
FIRST_PASS=$(_normalize_pass_order "$PASS_STATE_DIR" "$(date +%s)" | awk 'NR == 1 { print }')
if [[ "$FIRST_PASS" == "label_invariants" ]]; then
	print_result "future-dated normalize pass stamp sorts first" 0
else
	print_result "future-dated normalize pass stamp sorts first" 1 "(first: ${FIRST_PASS})"
fi

# GH#42708: a closing PR created early (old number) but merged recently must
# reach the lookup even when >200 newer-numbered merged PRs exist, while open
# and closed-unmerged PRs and missing merge timestamps stay rejected. One
# batched lookup per repo (bounded pages, no per-issue search).
_rest_api_call() {
	printf 'call\n' >>"${TEST_ROOT}/oimp_calls"
	case "$4" in
	*page=1) jq -cn '[{number:10,merged_at:"2026-12-11T17:21:00Z",body:"Resolves #555"},{number:11,merged_at:null,body:"Resolves #556"},{number:12,merged_at:null,state:"closed",body:"Fixes #557"}] + [range(1000;1097) | {number:.,merged_at:"2026-12-11T10:00:00Z",body:""}]' ;;
	*) printf '[]\n' ;;
	esac
	return 0
}
_gh_pr_list_merged() {
	jq -cn '[range(2000;2200) | {number:.,mergedAt:"2026-12-11T10:00:00Z",body:""}]'
	return 0
}
: >"${TEST_ROOT}/oimp_calls"
OIMP_LOOKUP=$(_build_oimp_lookup_for_slug owner/repo)
OIMP_MATCH=$(_pir_lookup_oimp_pr_for_issue 555 "$OIMP_LOOKUP")
OIMP_CALLS=$(wc -l <"${TEST_ROOT}/oimp_calls" | tr -d ' ')
if [[ "$OIMP_MATCH" == "10" && "$OIMP_LOOKUP" != *"556="* && "$OIMP_LOOKUP" != *"557="* && "$OIMP_CALLS" -le 3 ]]; then
	print_result "GH#42708: late-merged older-number PR is in OIMP lookup; unmerged rejected; bounded calls" 0
else
	print_result "GH#42708: late-merged older-number PR is in OIMP lookup; unmerged rejected; bounded calls" 1 \
		"(lookup=${OIMP_LOOKUP} match=${OIMP_MATCH} calls=${OIMP_CALLS})"
fi

# =============================================================================
# Summary
# =============================================================================
echo
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '%sAll %d tests passed%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TEST_RESET"
	exit 0
else
	printf '%s%d / %d tests failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_RESET"
	exit 1
fi
