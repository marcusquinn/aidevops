#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#40678: shared creation guards and deterministic legacy title repair.
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
# shellcheck source=../full-loop-helper-subject.sh
source "$SCRIPTS_DIR/full-loop-helper-subject.sh"

expect_failure() {
	if "$@"; then
		printf 'FAIL: expected rejection: %s\n' "$*" >&2
		exit 1
	fi
	return 0
}

expect_failure _full_loop_valid_squash_subject 't14699b: fix: x'
[[ "$(_full_loop_normalize_subject 't14699b: fix: x' 40678)" == 'GH#40678: fix: x' ]]
[[ "$(_full_loop_normalize_subject 't14699: fix: x' 40678)" == 't14699: fix: x' ]]
[[ "$(_full_loop_normalize_subject 'fix: x' 40678)" == 'fix: x' ]]
for issue in '' 0 unknown $'1\n2'; do
	expect_failure _full_loop_normalize_subject 't14699b: fix: x' "$issue"
done
for title in 'Document x' 't14699b: WIP: x' $'t14699b: fix: x\nmalicious'; do
	expect_failure _full_loop_normalize_subject "$title" 40678
done

expect_failure _full_loop_prepare_create_title issue --title 't14699b: fix: x'
expect_failure _full_loop_prepare_create_title pr --title 't14699b: fix: x'
expect_failure _full_loop_prepare_create_title pr --title 't14699b: fix: x' --body $'Resolves #1\nFixes #2'
expect_failure _full_loop_prepare_create_title pr --title 't14699b: fix: x' --body 'Resolves other/repo#1'
_full_loop_prepare_create_title issue --title 'fix: new follow-up'
_full_loop_prepare_create_title pr --repo owner/repo -t 't14699b: fix: x' --body 'Resolves #40678'
[[ "${_FULL_LOOP_CREATE_ARGS[3]}" == 'GH#40678: fix: x' ]]
printf 'For #40678\n' >"$ROOT/body.md"
_full_loop_prepare_create_title pr '--title=t14699b: fix: x' --body-file "$ROOT/body.md"
[[ "${_FULL_LOOP_CREATE_ARGS[0]}" == '--title=GH#40678: fix: x' ]]

# Exercise the direct-CLI adapter and both wrapper entry points, stopping the
# wrappers at the transport boundary rather than contacting GitHub.
_SHIM_DIR="$SCRIPTS_DIR"
# shellcheck source=../gh-write-policy-lib.sh
source "$SCRIPTS_DIR/gh-write-policy-lib.sh"
_modified_args=(pr create --title 't14699b: fix: x' --body 'Closes #40678')
_shim_validate_create_task_title
[[ "${_modified_args[3]}" == 'GH#40678: fix: x' ]]
_modified_args=(issue create --title 't14699b: fix: x')
expect_failure _shim_validate_create_task_title

eval "$(sed -n '/^gh_create_pr()/,/^}/p; /^gh_create_issue()/,/^}/p; /^_gh_create_pr_prepare_title()/,/^}/p' "$SCRIPTS_DIR/shared-gh-wrappers-create.sh")"
_gh_wrapper_enter_cleanup_scope() { return 0; }
_gh_wrapper_normalize_stdin_body_file() { _GH_WRAPPER_BODY_FILE_ARGS=("$@"); return 0; }
gh_record_call() { return 0; }
captured=()
_gh_wrapper_prepare_write_args() { captured=("$@"); return 1; }
expect_failure gh_create_pr --title 't14699b: fix: x' --body 'Fixes #40678'
[[ "${captured[2]}" == 'GH#40678: fix: x' ]]
captured=()
expect_failure gh_create_issue --title 't14699b: fix: x'
[[ "${#captured[@]}" -eq 0 ]]

# GH#40972: subject functions now live in the sourced message module.
# shellcheck source=../full-loop-helper-merge-message.sh
source "$SCRIPTS_DIR/full-loop-helper-merge-message.sh"
eval "$(sed -n '/^_merge_resolve_squash_subject()/,/^}/p; /^_merge_record_subject_repair()/,/^}/p' "$SCRIPTS_DIR/full-loop-helper-merge.sh")"
print_info() { printf '%s\n' "$*" >&2; return 0; }
print_error() { printf '%s\n' "$*" >&2; return 0; }
title='t14699b: fix: x'
TEST_LINKED_ISSUE=40678
TEST_COMMENTS='[[{"id":123,"user":{"login":"test-user"},"body":"<!-- MERGE_SUMMARY -->\nVerified scoped checks."}]]'
_merge_linked_issue_numbers() { printf '%s\n' "$TEST_LINKED_ISSUE"; return 0; }
_flm_gh_read() {
	local request="$*"
	case "$request" in
	*'--json title') jq -n --arg title "$title" '{title:$title}' ;;
	*'/commits?'*) printf '[[{"sha":"abc","commit":{"message":"fix: x"}}]]\n' ;;
	*'api user'*) printf 'test-user\n' ;;
	*'/comments?'*) printf '%s\n' "$TEST_COMMENTS" ;;
	*) return 1 ;;
	esac
	return 0
}
gh_pr_edit_safe() { printf '%s\n' "$*" >>"$ROOT/title-edits"; return 0; }
gh_pr_comment() {
	local body_file="${5}"
	cp "$body_file" "$ROOT/supplemental-summary.md"
	return 0
}
TEST_GATE_RC=0
_merge_pre_merge_gate_with_admission_retry() {
	printf 'rechecked\n' >>"$ROOT/gate-rechecks"
	return "$TEST_GATE_RC"
}
SCRIPT_DIR="$ROOT"
cat >"$ROOT/gh-write-helper.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2 $3" == 'pr comment-edit 123' ]]
[[ "$6 $7 $8" == '--target 900 --body-file' ]]
cp "$9" "${BASH_SOURCE[0]%/*}/summary.md"
STUB
[[ "$(_merge_resolve_squash_subject 900 owner/repo)" == 'GH#40678: fix: x (#900)' ]]
grep -q 'Title repair: replaced an invalid task prefix with GH#40678:' "$ROOT/summary.md"
grep -q -- '--title GH#40678: fix: x' "$ROOT/title-edits"
[[ "$(wc -l <"$ROOT/gate-rechecks")" -eq 1 ]]

# A subsequent call with the repaired live title must not write again.
title='GH#40678: fix: x'
[[ "$(_merge_resolve_squash_subject 900 owner/repo)" == 'GH#40678: fix: x (#900)' ]]
[[ "$(wc -l <"$ROOT/title-edits")" -eq 1 ]]
title='t14699b: fix: x'
TEST_LINKED_ISSUE=$'1\n2'
expect_failure _merge_resolve_squash_subject 900 owner/repo
[[ "$(wc -l <"$ROOT/title-edits")" -eq 1 ]]
TEST_LINKED_ISSUE=40678
TEST_GATE_RC=1
expect_failure _merge_resolve_squash_subject 900 owner/repo
[[ "$(wc -l <"$ROOT/gate-rechecks")" -eq 2 ]]
TEST_COMMENTS='[[]]'
_merge_record_subject_repair 900 owner/repo 40678
grep -q 'Merge summary: title repair' "$ROOT/supplemental-summary.md"
TEST_COMMENTS='[[{"id":124,"user":{"login":"other-runner"},"body":"<!-- MERGE_SUMMARY -->"}]]'
_merge_record_subject_repair 900 owner/repo 40678
grep -q 'GH#40678:' "$ROOT/supplemental-summary.md"
printf 'PASS: subject normalization, creation routes, merge repair and idempotence\n'
