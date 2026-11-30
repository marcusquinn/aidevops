#!/usr/bin/env bash
# shellcheck disable=SC2154  # variables are set by sourced claim-task-id.sh functions
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-claim-task-id-no-orphan.sh — t2548 regression guard.
#
# Asserts that `_ensure_todo_entry_written()` in claim-task-id.sh appends a
# TODO.md entry with ref:GH#NNN after a verified issue creation when the
# task ID is not yet present in TODO.md.
#
# Production failure (t2548):
#   `claim-task-id.sh --title X --description Y` created a GitHub issue
#   (via _try_issue_sync_delegation OR the bare `gh issue create` fallback)
#   but NEVER wrote a TODO.md entry when the task ID wasn't already
#   registered in TODO.md. `_push_process_task` in issue-sync-helper.sh
#   silently returns 0 when `target_task` is missing from TODO.md;
#   `add_gh_ref_to_todo` is a modify-existing-line helper and no-ops.
#   Evidence: 4/4 orphans from one ILDS session 2026-04-20 (t135-t138).
#
# Fix (Option A, t2548): idempotent `_ensure_todo_entry_written` helper
# called from `create_github_issue` on both the delegation success path
# and the bare-fallback path.
#
# Tests:
#   1. Missing entry + no Backlog → appended at EOF with ref
#   2. Missing entry + Backlog section present → appended inside Backlog
#   3. Entry already present → ref stamped, no duplicate added
#   4. Empty labels → no tag suffix, still valid line
#   5. Reserved-prefix labels (status:, tier:, origin:) are skipped
#   6. `bug` / `enhancement` labels map to `#bug` / `#feat` tags
#   7. No TODO.md file → silent no-op (non-fatal)
#   8. Empty task_id or issue_num → silent no-op (non-fatal)
#   9. Existing entry with a different GH ref returns failure
#   10. issue-sync no-number + duplicate recovery stamps TODO ref
#   11. bare fallback recovers partial ref persistence without duplicates
#   12. delegated creation reports mapping persistence failure
#   13. long TODO early-match verification is SIGPIPE-safe under pipefail
#   14. supplied description normalization failures retain a typed cause
#   15. normalization failures report an actionable secured-ID recovery path
#   16. rejected descriptions fail pre-allocation validation
#   17. canonical TODO advisory stays out of captured stdout
#   18. non-numeric issue creator output is not emitted as a reference
#   19. tip-only reconcile reads shallow only in isolated Git contexts
#   20. discovery failures expose the configured HTTPS timeout budget

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
CLAIM_SCRIPT="${SCRIPT_DIR}/../claim-task-id.sh"

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
BLUE=$'\033[0;34m'
NC=$'\033[0m'

PASS=0
FAIL=0
ERRORS=""

pass() {
	local name="$1"
	printf '%s[PASS]%s %s\n' "$GREEN" "$NC" "$name"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	printf '%s[FAIL]%s %s\n' "$RED" "$NC" "$name"
	[[ -n "$detail" ]] && printf '       %s\n' "$detail"
	FAIL=$((FAIL + 1))
	ERRORS="${ERRORS}\n  - ${name}: ${detail}"
	return 0
}

# Source claim-task-id.sh to gain access to internal helper functions.
# The BASH_SOURCE guard in the script prevents main() from running.
# shellcheck disable=SC1090
if ! source "$CLAIM_SCRIPT" 2>/dev/null; then
	printf '%s[FATAL]%s Failed to source %s\n' "$RED" "$NC" "$CLAIM_SCRIPT" >&2
	exit 1
fi

if ! declare -F _ensure_todo_entry_written >/dev/null 2>&1; then
	printf '%s[FATAL]%s _ensure_todo_entry_written not defined after sourcing\n' \
		"$RED" "$NC" >&2
	exit 1
fi

# Issue creation now requires a verified publication blocker before local
# planning lands. These persistence tests isolate TODO/ref convergence; the
# blocker failure path is covered by test-issue-sync-publication-pending.sh.
_verify_publication_pending_label() { return 0; }

printf '%sRunning _ensure_todo_entry_written tests (t2548)%s\n' "$BLUE" "$NC"

# ---------------------------------------------------------------------------
# Test 1 — Missing entry + no Backlog section → appended at EOF
# ---------------------------------------------------------------------------
test_missing_no_backlog() {
	local name="1: missing entry + no Backlog → appended at EOF with ref"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	cat >"${tmpdir}/TODO.md" <<'EOF'
# Project TODO

## Ready

- [ ] t001 pre-existing ref:GH#1

## Done

- [x] t000 historical ref:GH#0
EOF

	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" "" "$tmpdir"

	if grep -qE "^- \[ \] t2548 fix orphan bug ref:GH#20180$" "${tmpdir}/TODO.md"; then
		pass "$name"
	else
		fail "$name" "line not found: $(grep 't2548' "${tmpdir}/TODO.md" || echo '(none)')"
	fi
	return 0
}
test_missing_no_backlog

# ---------------------------------------------------------------------------
# Test 2 — Missing entry + Backlog section → appended inside Backlog
# ---------------------------------------------------------------------------
test_missing_with_backlog() {
	local name="2: missing entry + Backlog present → appended inside Backlog"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	cat >"${tmpdir}/TODO.md" <<'EOF'
# Project TODO

## Tasks

- [ ] t001 existing task ref:GH#1

## Backlog

- [ ] t002 backlog item ref:GH#2

## Done

- [x] t000 done ref:GH#0
EOF

	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" "" "$tmpdir"

	# Line must exist AND appear between ## Backlog and ## Done
	local backlog_line done_line new_line
	backlog_line=$(grep -n '^## Backlog' "${tmpdir}/TODO.md" | cut -d: -f1)
	done_line=$(grep -n '^## Done' "${tmpdir}/TODO.md" | cut -d: -f1)
	new_line=$(grep -n 't2548' "${tmpdir}/TODO.md" | cut -d: -f1)

	if [[ -n "$new_line" && -n "$backlog_line" && -n "$done_line" ]] \
		&& [[ "$new_line" -gt "$backlog_line" ]] \
		&& [[ "$new_line" -lt "$done_line" ]]; then
		pass "$name"
	else
		fail "$name" "backlog=${backlog_line} done=${done_line} new=${new_line:-absent}"
	fi
	return 0
}
test_missing_with_backlog

# ---------------------------------------------------------------------------
# Test 3 — Entry already present → no duplicate line added
# ---------------------------------------------------------------------------
test_entry_already_present() {
	local name="3: entry already present → no duplicate line added"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	cat >"${tmpdir}/TODO.md" <<'EOF'
# Tasks

- [ ] t2548 fix orphan bug ref:GH#20180
EOF

	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" "" "$tmpdir"

	local count
	count=$(grep -c 't2548' "${tmpdir}/TODO.md" 2>/dev/null || true)
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	if [[ "$count" -eq 1 ]]; then
		pass "$name"
	else
		fail "$name" "expected 1 occurrence, got ${count}"
	fi
	return 0
}
test_entry_already_present

# ---------------------------------------------------------------------------
# Test 4 — Empty labels → no tag suffix, valid line
# ---------------------------------------------------------------------------
test_empty_labels() {
	local name="4: empty labels → no tag suffix in appended line"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	printf '# Tasks\n\n' >"${tmpdir}/TODO.md"

	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" "" "$tmpdir"

	if grep -qE "^- \[ \] t2548 fix orphan bug ref:GH#20180$" "${tmpdir}/TODO.md"; then
		pass "$name"
	else
		fail "$name" "$(grep 't2548' "${tmpdir}/TODO.md" || echo '(none)')"
	fi
	return 0
}
test_empty_labels

# ---------------------------------------------------------------------------
# Test 5 — Reserved-prefix labels skipped; plain labels become tags
# ---------------------------------------------------------------------------
test_reserved_label_filtering() {
	local name="5: reserved-prefix labels filtered; plain labels become tags"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	printf '# Tasks\n\n' >"${tmpdir}/TODO.md"

	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" \
		"status:queued,tier:standard,origin:worker,auto-dispatch" "$tmpdir"

	if grep -qE "^- \[ \] t2548 fix orphan bug #auto-dispatch ref:GH#20180$" \
		"${tmpdir}/TODO.md"; then
		pass "$name"
	else
		fail "$name" "$(grep 't2548' "${tmpdir}/TODO.md" || echo '(none)')"
	fi
	return 0
}
test_reserved_label_filtering

# ---------------------------------------------------------------------------
# Test 6 — `bug` / `enhancement` labels map to `#bug` / `#feat`
# ---------------------------------------------------------------------------
test_label_mapping() {
	local name="6: bug/enhancement labels map to #bug/#feat"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	printf '# Tasks\n\n' >"${tmpdir}/TODO.md"

	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" \
		"bug,enhancement" "$tmpdir"

	if grep -qE "^- \[ \] t2548 fix orphan bug #bug #feat ref:GH#20180$" \
		"${tmpdir}/TODO.md"; then
		pass "$name"
	else
		fail "$name" "$(grep 't2548' "${tmpdir}/TODO.md" || echo '(none)')"
	fi
	return 0
}
test_label_mapping

# ---------------------------------------------------------------------------
# Test 7 — No TODO.md file → silent no-op
# ---------------------------------------------------------------------------
test_no_todo_file() {
	local name="7: no TODO.md → silent no-op (non-fatal)"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	local rc=0
	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" "" "$tmpdir" || rc=$?
	if [[ $rc -eq 0 ]]; then
		pass "$name"
	else
		fail "$name" "returned non-zero: $rc"
	fi
	return 0
}
test_no_todo_file

# ---------------------------------------------------------------------------
# Test 8 — Empty task_id or issue_num → silent no-op
# ---------------------------------------------------------------------------
test_empty_task_id() {
	local name="8: empty task_id → silent no-op"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	printf '# Tasks\n\n' >"${tmpdir}/TODO.md"

	local rc=0
	_ensure_todo_entry_written "" "20180" "fix orphan bug" "" "$tmpdir" || rc=$?
	local lc
	lc=$(wc -l <"${tmpdir}/TODO.md")
	if [[ $rc -eq 0 && "$lc" -le 3 ]]; then
		pass "$name"
	else
		fail "$name" "rc=${rc} lines=${lc}"
	fi
	return 0
}
test_empty_task_id

# ---------------------------------------------------------------------------
# Test 9 — Existing entry with a different GH ref must fail verification
# ---------------------------------------------------------------------------
test_existing_wrong_ref_fails() {
	local name="9: existing entry with different GH ref → returns failure"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	cat >"${tmpdir}/TODO.md" <<'EOF'
# Tasks

- [ ] t2548 fix orphan bug ref:GH#99999
EOF

	local rc=0
	_ensure_todo_entry_written "t2548" "20180" "fix orphan bug" "" "$tmpdir" || rc=$?
	if [[ $rc -ne 0 ]]; then
		pass "$name"
	else
		fail "$name" "expected non-zero when ref:GH#20180 could not be verified"
	fi
	return 0
}
test_existing_wrong_ref_fails

# ---------------------------------------------------------------------------
# Test 10 — issue-sync creates but emits no number; duplicate recovery still
# stamps TODO.md with the recovered issue number before create_github_issue
# reports success (GH#22381).
# ---------------------------------------------------------------------------
test_issue_sync_no_number_duplicate_recovery_stamps_ref() {
	local name="10: issue-sync no-number duplicate recovery stamps TODO ref"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	cat >"${tmpdir}/TODO.md" <<'EOF'
# Project TODO

## Backlog

- [ ] t3481 Preserve TODO refs after fallback issue creation #bug #auto-dispatch
EOF

	_try_issue_sync_delegation() {
		return 1
	}
	_check_duplicate_issue() {
		printf '22370'
		return 0
	}

	local issue_num rc=0
	issue_num=$(create_github_issue \
		"t3481: Preserve TODO refs after fallback issue creation" \
		"description not used on duplicate recovery" \
		"bug,auto-dispatch" \
		"$tmpdir") || rc=$?

	if [[ $rc -eq 0 && "$issue_num" == "22370" ]] && \
		grep -qE '^- \[ \] t3481 .*ref:GH#22370$' "${tmpdir}/TODO.md"; then
		pass "$name"
	else
		fail "$name" "rc=${rc} issue=${issue_num:-<empty>} line=$(grep 't3481' "${tmpdir}/TODO.md" || echo '(none)')"
	fi
	return 0
}
test_issue_sync_no_number_duplicate_recovery_stamps_ref

# ---------------------------------------------------------------------------
# Test 11 — issue-sync emits no number, bare fallback creates one issue, and a
# partial first TODO persistence result converges on retry. A second invocation
# recovers the same issue rather than creating a duplicate.
# ---------------------------------------------------------------------------
test_bare_fallback_partial_persistence_recovery() {
	local name="11: bare fallback converges partial persistence without duplicate"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	printf '# Project TODO\n\n## Backlog\n\n' >"${tmpdir}/TODO.md"

	_try_issue_sync_delegation() { return 1; }
	_extract_github_slug() { printf 'owner/repo\n'; return 0; }
	_auto_assign_issue() { return 0; }
	_interactive_session_auto_claim_new_task() { return 0; }
	_lock_maintainer_issue_at_creation() { return 0; }
	_link_parent_issue_post_create() { return 0; }
	_check_duplicate_issue() {
		if [[ -f "${tmpdir}/created" ]]; then
			printf '9290\n'
			return 0
		fi
		return 1
	}
	gh_create_issue() {
		printf 'created\n' >>"${tmpdir}/created"
		printf 'https://github.com/owner/repo/issues/9290\n'
		return 0
	}
	_ensure_todo_entry_written() {
		local task_id="$1" issue_num="$2" title="$3" labels="$4" repo_path="$5"
		if ! _todo_entry_has_gh_ref "$task_id" "$issue_num" "${repo_path}/TODO.md"; then
			_insert_todo_line "${repo_path}/TODO.md" \
				"- [ ] ${task_id} ${title#"${task_id}: "} #${labels%%,*} ref:GH#${issue_num}"
			return 1
		fi
		return 0
	}
	require_task_issue_mapping() {
		local task_id="$1" todo_file="$2" repo="$3" issue_num="$4"
		_todo_entry_has_gh_ref "$task_id" "$issue_num" "$todo_file" || return 1
		printf '%s|%s|%s\n' "$task_id" "$repo" "$issue_num" >"${tmpdir}/mapping"
		return 0
	}

	local first second rc=0
	first=$(create_github_issue "t9290: fallback recovery" "worker-ready body" \
		"bug,auto-dispatch" "$tmpdir") || rc=$?
	second=$(create_github_issue "t9290: fallback recovery" "worker-ready body" \
		"bug,auto-dispatch" "$tmpdir") || rc=$?
	local issue_count todo_count
	issue_count=$(wc -l <"${tmpdir}/created")
	todo_count=$(grep -c '^[[:space:]]*- \[ \] t9290 ' "${tmpdir}/TODO.md" || true)

	if [[ $rc -eq 0 && "$first" == "9290" && "$second" == "9290" && \
		"$issue_count" -eq 1 && "$todo_count" -eq 1 ]] && \
		grep -q '^t9290|owner/repo|9290$' "${tmpdir}/mapping"; then
		pass "$name"
	else
		fail "$name" "rc=${rc} first=${first:-none} second=${second:-none} issues=${issue_count} todos=${todo_count}"
	fi
	return 0
}
test_bare_fallback_partial_persistence_recovery

# ---------------------------------------------------------------------------
# Test 12 — delegated creation must not report success after the issue exists
# when durable task mapping convergence fails.
# ---------------------------------------------------------------------------
test_delegated_creation_mapping_failure() {
	local name="12: delegated creation reports mapping persistence failure"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	printf '# Project TODO\n' >"${tmpdir}/TODO.md"

	_try_issue_sync_delegation() { printf '9390\n'; return 0; }
	_auto_assign_issue() { return 0; }
	_interactive_session_auto_claim_new_task() { return 0; }
	_lock_maintainer_issue_at_creation() { return 0; }
	_link_parent_issue_post_create() { return 0; }
	_converge_created_issue_ref() { return 1; }

	local output="" rc=0
	output=$(create_github_issue "t9390: delegated recovery" "worker-ready body" \
		"bug,auto-dispatch" "$tmpdir") || rc=$?
	if [[ $rc -ne 0 && -z "$output" ]]; then
		pass "$name"
	else
		fail "$name" "expected non-zero with no reported issue number; rc=${rc} output=${output:-<empty>}"
	fi
	return 0
}
test_delegated_creation_mapping_failure

# ---------------------------------------------------------------------------
# Test 13 — grep -q used to close its input after an early match, causing the
# strip_code_fences producer to receive SIGPIPE on long TODO files. Under
# pipefail that made a present ref look absent.
# ---------------------------------------------------------------------------
test_long_todo_early_match_is_pipefail_safe() {
	local name="13: long TODO early-match verification is pipefail-safe"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	printf '%s\n' '- [ ] t9490 durable mapping ref:GH#9490' >"${tmpdir}/TODO.md"
	local i
	for ((i = 0; i < 50000; i++)); do
		printf -- '- [ ] t%05d unrelated task without a GitHub ref\n' "$i"
	done >>"${tmpdir}/TODO.md"

	local rc=0
	(
		set -o pipefail
		_todo_entry_has_gh_ref "t9490" "9490" "${tmpdir}/TODO.md"
	) || rc=$?
	if [[ $rc -eq 0 ]]; then
		pass "$name"
	else
		fail "$name" "present early ref returned ${rc} under pipefail"
	fi
	return 0
}
test_long_todo_early_match_is_pipefail_safe

# ---------------------------------------------------------------------------
# Test 14 — a supplied non-empty description with ambiguous legacy scope must
# retain the normalizer failure instead of being classified as missing input.
# ---------------------------------------------------------------------------
test_supplied_description_normalization_failure_is_typed() {
	local name="14: supplied description normalization failure retains typed cause"
	local tmpdir old_repo body rc=0
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	old_repo="$REPO_PATH"
	REPO_PATH="$tmpdir"

	body=$(_compose_issue_body "t9590: typed composition failure" \
		$'## What\n\nPreserve this non-empty description.\n\n### Files to Modify\n\n- `.agents/scripts/claim-task-id.sh`\n\n## Acceptance Criteria\n\n- [ ] Report the real cause.' \
		2>"${tmpdir}/compose-error") || rc=$?
	REPO_PATH="$old_repo"

	if [[ $rc -eq "$CLAIM_COMPOSE_NORMALIZE_RC" && -z "$body" ]] &&
		grep -q 'Files Scope requires owned author-side repair' "${tmpdir}/compose-error"; then
		pass "$name"
	else
		fail "$name" "rc=${rc} body=${body:-<empty>} error=$(<"${tmpdir}/compose-error")"
	fi
	return 0
}
test_supplied_description_normalization_failure_is_typed

# ---------------------------------------------------------------------------
# Test 15 — caller-facing diagnostics name normalization and give the secured
# task ID a deterministic recovery path.
# ---------------------------------------------------------------------------
test_normalization_failure_reports_recovery_path() {
	local name="15: normalization failure reports secured-ID recovery path"
	local tmpdir
	tmpdir=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN

	_report_issue_body_compose_failure "t9590: typed composition failure" \
		"$CLAIM_COMPOSE_NORMALIZE_RC" 2>"${tmpdir}/diagnostic"

	if grep -q 'supplied description failed canonical body normalization' "${tmpdir}/diagnostic" &&
		grep -q 'issue-sync-helper.sh push t9590' "${tmpdir}/diagnostic"; then
		pass "$name"
	else
		fail "$name" "diagnostic=$(<"${tmpdir}/diagnostic")"
	fi
	return 0
}
test_normalization_failure_reports_recovery_path

# ---------------------------------------------------------------------------
# Test 16 — rejected descriptions fail before allocation can run.
# ---------------------------------------------------------------------------
test_rejected_description_fails_preallocation_validation() {
	local name="16: rejected description fails pre-allocation validation"
	local body rc=0
	body=$'## What\n\nReject ambiguous scope.\n\n### Files Scope\n\n- EDIT: `bad/path.sh`\n'
	NO_ISSUE=false
	DRY_RUN=false
	OFFLINE_MODE=false
	TASK_DESCRIPTION="$body"

	_validate_description_scope_before_allocation >/dev/null 2>&1 || rc=$?
	if [[ $rc -eq 1 ]]; then
		pass "$name"
	else
		fail "$name" "expected validation rc=1, got ${rc}"
	fi
	return 0
}
test_rejected_description_fails_preallocation_validation

# ---------------------------------------------------------------------------
# Test 17 — canonical-checkout TODO guidance is advisory stderr, never an
# issue-number capture contaminant on stdout.
# ---------------------------------------------------------------------------
test_canonical_todo_advisory_is_stderr_only() {
	local name="17: canonical TODO advisory is stderr-only"
	local issue_lib="${CLAIM_SCRIPT%claim-task-id.sh}claim-task-id-issue.sh"
	if grep -q 'TODO.md was not changed in canonical checkout.*>&2' "$issue_lib"; then
		pass "$name"
	else
		fail "$name" "canonical advisory is not redirected to stderr"
	fi
	return 0
}
test_canonical_todo_advisory_is_stderr_only

# ---------------------------------------------------------------------------
# Test 18 — noisy issue-creation output cannot pollute ref= output.
# ---------------------------------------------------------------------------
test_non_numeric_issue_output_is_rejected() {
	local name="18: non-numeric issue output is rejected"
	local output
	TASK_TITLE="capture guard"
	TASK_DESCRIPTION=""
	TASK_LABELS=""
	check_cli() { return 0; }
	create_github_issue() { printf 'TODO advisory\n123\n'; return 0; }

	output=$(_main_create_issues 9592 github)
	if [[ "$output" == *'_issue_first_num='* ]] && [[ "$output" != *'_issue_first_num=123'* ]]; then
		pass "$name"
	else
		fail "$name" "output=${output}"
	fi
	return 0
}
test_non_numeric_issue_output_is_rejected

# A default-branch reconcile read needs the tip's file, unlike the counter
# branch's CAS parent. The shallow flag must not leak into a shared worktree.
test_reconcile_tip_fetch_depth() {
	local name="19: default-counter reconcile fetch is shallow only when isolated"
	local tmpdir
	tmpdir=$(mktemp -d) || return 1
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	(
		REMOTE_NAME=origin
		COUNTER_BRANCH=task-id-counter
		COUNTER_FILE=.task-counter
		_CLAIM_COUNTER_CONTEXT_ROOT="$tmpdir"
		CAS_GIT_CONTEXT_PATH="$tmpdir/repository.git"
		_run_git_with_ssh_fallback() { printf '%s\n' "$*" >>"$tmpdir/fetches"; return 0; }
		_counter_git() { printf '23\n'; return 0; }
		_cas_read_default_counter_for_reconcile main >/dev/null
		CAS_GIT_CONTEXT_PATH=""
		_cas_read_default_counter_for_reconcile main >/dev/null
	)
	if [[ $(<"$tmpdir/fetches") == *$'fetch -q --depth=1 --no-tags --filter=blob:none origin main\n'* ]] &&
		[[ $(<"$tmpdir/fetches") == *'fetch -q origin main'* ]]; then
		pass "$name"
	else
		fail "$name" "fetches=$(<"$tmpdir/fetches")"
	fi
	return 0
}
test_reconcile_tip_fetch_depth

test_discovery_timeout_diagnostic() {
	local name="20: failed discovery names the HTTPS timeout budget"
	local tmpdir
	tmpdir=$(mktemp -d) || return 1
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	(
		_COUNTER_BRANCH_SET=false
		OFFLINE_MODE=false
		COUNTER_BRANCH=main
		DEFAULT_BRANCH=main
		REMOTE_NAME=origin
		CAS_HTTPS_TIMEOUT_S=30
		_run_git_with_ssh_fallback() {
			[[ " $* " == *' ls-remote '* ]] && return 1
			return 124
		}
		log_error() { printf '%s\n' "$*" >>"$tmpdir/diagnostic"; return 0; }
		_task_counter_status() { return 0; }
		resolve_implicit_counter_branch "$tmpdir" >/dev/null
	) || true
	if grep -q 'COUNTER_BRANCH_DISCOVERY_ERROR:.*fetch_rc=124, probe_rc=1, CAS_HTTPS_TIMEOUT_S=30' "$tmpdir/diagnostic"; then
		pass "$name"
	else
		fail "$name" "diagnostic=$(<"$tmpdir/diagnostic")"
	fi
	return 0
}
test_discovery_timeout_diagnostic

# GH#33157: the reconcile floor comes from remote TODO.md, not the local file.
test_reconcile_seed_uses_remote_todo() {
	local name="21: reconcile seed uses remote TODO.md, ignoring stale local TODO.md"
	local tmpdir seed
	tmpdir=$(mktemp -d) || return 1
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	printf -- '- [ ] t100 stale local\n' >"${tmpdir}/TODO.md"
	seed=$(
		REMOTE_NAME=origin
		COUNTER_BRANCH=develop
		_counter_git() {
			[[ "$*" == "show origin/develop:TODO.md" ]] || return 1
			printf -- '- [ ] t100 old\n- [x] t18420 newer\n'
			return 0
		}
		_cas_reconciled_counter_value "$tmpdir" 18414 18414 develop
	)
	if [[ "$seed" == "18421" ]]; then
		pass "$name"
	else
		fail "$name" "seed=${seed}"
	fi
	return 0
}
test_reconcile_seed_uses_remote_todo

# GH#33157: same tNNN prefix + different title is a collision; same title recovers.
test_duplicate_check_title_collision() {
	local name="22: prefix match with a different title is TASK_ID_COLLISION (rc=2)"
	local out rc=0 rc_same=0 out_same
	local res
	# Earlier tests stub this helper; load the real one in a subshell.
	res=$(
		unset _CLAIM_TASK_ID_ISSUE_LIB_LOADED
		# shellcheck disable=SC1090
		source "${CLAIM_SCRIPT%claim-task-id.sh}claim-task-id-issue.sh" 2>/dev/null
		gh() {
			if [[ "$1" == "repo" ]]; then
				printf 'owner/repo\n'
			else
				printf '[{"number":77,"title":"t18419: another feature"}]\n'
			fi
			return 0
		}
		r1=0
		r2=0
		o1=$(_check_duplicate_issue "t18419: ci: declare things" 2>/dev/null) || r1=$?
		o2=$(_check_duplicate_issue "t18419: Another  feature" 2>/dev/null) || r2=$?
		printf '%s|%s|%s|%s\n' "$r1" "$o1" "$r2" "$o2"
	)
	IFS='|' read -r rc out rc_same out_same <<<"$res"
	if [[ $rc -eq 2 && -z "$out" && $rc_same -eq 0 && "$out_same" == "77" ]]; then
		pass "$name"
	else
		fail "$name" "rc=${rc} out=${out} rc_same=${rc_same} out_same=${out_same}"
	fi
	return 0
}
test_duplicate_check_title_collision

test_create_issue_reports_collision() {
	local name="23: create_github_issue fails on collision instead of recovering"
	local tmpdir out rc=0
	tmpdir=$(mktemp -d) || return 1
	# shellcheck disable=SC2064
	trap "rm -rf '$tmpdir'" RETURN
	printf '# Project TODO\n' >"${tmpdir}/TODO.md"
	out=$(
		# Earlier tests stub create_github_issue; restore the real one.
		# The platform module (create_github_issue) is source-guarded; clear
		# the guard so re-sourcing restores the real function.
		unset _CLAIM_TASK_ID_PLATFORM_LIB_LOADED
		# shellcheck disable=SC1090
		source "$CLAIM_SCRIPT" 2>/dev/null
		_try_issue_sync_delegation() { return 1; }
		_extract_github_slug() { printf 'owner/repo\n'; return 0; }
		_check_duplicate_issue() { return 2; }
		create_github_issue "t18419: mine" "desc" "bug" "$tmpdir" 2>/dev/null
	) || rc=$?
	if [[ $rc -ne 0 && -z "$out" ]]; then
		pass "$name"
	else
		fail "$name" "rc=${rc} out=${out}"
	fi
	return 0
}
test_create_issue_reports_collision

test_scope_check_inline_code_comment_opener() {
	local name="24: scope-check ignores comment opener inside inline code"
	local helper="${CLAIM_SCRIPT%/*}/brief-readiness-helper.sh"
	local body out rc=0
	body=$'- Match the `<!-- aidevops:generator=x` marker.\n\n### Files Scope\n\n- `.agents/scripts/example.sh`\n'
	out=$(bash "$helper" scope-check "$body" 2>&1) || rc=$?
	if [[ $rc -eq 0 ]]; then
		pass "$name"
	else
		fail "$name" "rc=${rc} out=${out}"
	fi
	return 0
}
test_scope_check_inline_code_comment_opener

test_scope_check_unclosed_comment_names_cause() {
	local name="25: scope-check names an unclosed HTML comment hiding Files Scope"
	local helper="${CLAIM_SCRIPT%/*}/brief-readiness-helper.sh"
	local body out rc=0
	body=$'Intro <!-- never closed\n\n### Files Scope\n\n- `.agents/scripts/example.sh`\n'
	out=$(bash "$helper" scope-check "$body" 2>&1) || rc=$?
	if [[ $rc -ne 0 && "$out" == *"unclosed HTML comment"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=${rc} out=${out}"
	fi
	return 0
}
test_scope_check_unclosed_comment_names_cause

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf '\n'
printf '%sResults: %d passed, %d failed%s\n' "$BLUE" "$PASS" "$FAIL" "$NC"
if [[ $FAIL -gt 0 ]]; then
	printf '%sFailed tests:%s%s\n' "$RED" "$NC" "$ERRORS"
	exit 1
fi
exit 0
