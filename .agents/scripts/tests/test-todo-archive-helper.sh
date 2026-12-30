#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-todo-archive-helper.sh — regression checks for the monthly TODO.md
# archive (GH#41532): rows move verbatim, live work stays, reruns are no-ops,
# and the task-ID and lookup readers still see archived rows.
#
# Usage: bash .agents/scripts/tests/test-todo-archive-helper.sh

set -u

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPTS_DIR=$(cd "${TESTS_DIR}/.." && pwd)
HELPER="${SCRIPTS_DIR}/todo-archive-helper.sh"
PASSED=0
FAILED=0
WORK=""

pass() {
	local name="$1"
	PASSED=$((PASSED + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	FAILED=$((FAILED + 1))
	printf 'FAIL %s %s\n' "$name" "$detail"
	return 0
}

cleanup() {
	[[ -n "$WORK" && -d "$WORK" ]] && rm -rf "$WORK"
	return 0
}
trap cleanup EXIT

write_fixture() {
	local repo="$1"
	mkdir -p "${repo}/todo/tasks" || return 1
	cat >"${repo}/TODO.md" <<'EOF'
# TODO

## Format

```markdown
- [x] t1 example completed:2020-01-01
```

## Ready

- [ ] t50 open task ref:GH#500 logged:2026-10-01

## Routines

- [x] r1 enabled routine repeat:daily(@01:00)

## Done

- [x] t40 current-month task ref:GH#400 completed:2026-12-02
- [x] t30 October task ref:GH#300 completed:2026-10-03
  - notes line kept with its parent
- [x] t20 parent with live child ref:GH#200 completed:2026-09-04
  - [ ] t20.1 open child ref:GH#201
- [x] t10 November task ref:GH#100 completed:2026-11-05

## Declined

- [-] t60 declined idea ref:GH#600 declined:2026-08-06
- [-] t61 pending close ref:GH#601 declined:2026-08-06
- [-] t62 lookup failed ref:GH#602 declined:2026-08-06
EOF
	return 0
}

# Nonblank task/notes lines, sorted, excluding generated archive headers and markers.
content_lines() {
	local repo="$1"
	local path=""
	for path in "${repo}/TODO.md" "${repo}"/todo/done/*.md; do
		[[ -f "$path" ]] || continue
		grep -vE '^$|^<!-- |^# Archived tasks|^Completed and declined|^Lines are verbatim' "$path"
	done | LC_ALL=C sort
	return 0
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/todo-archive-test.XXXXXX") || exit 1
export TODO_ARCHIVE_REPO_SLUG=example/project
gh() {
	local number="$3" slug="$5"
	[[ "$slug" == example/project ]] || return 1
	case "$number" in
	600) printf 'CLOSED\n' ;;
	601) printf 'OPEN\n' ;;
	*) return 1 ;;
	esac
	return 0
}
export -f gh
REPO="${WORK}/repo"
write_fixture "$REPO" || exit 1
BEFORE=$(content_lines "$REPO")

out=$(bash "$HELPER" archive --repo "$REPO" --before 2026-12 2>&1)
if [[ "$out" == *"TODO_ARCHIVE=archived moved=3 "* ]]; then
	pass "archives the three closed ended-month blocks"
else
	fail "archives the three closed ended-month blocks" "$out"
fi

AFTER=$(content_lines "$REPO")
if [[ "$BEFORE" == "$AFTER" ]]; then
	pass "line multiset is preserved across TODO.md and archives"
else
	fail "line multiset is preserved across TODO.md and archives"
fi

for kept in "t50 open task" "r1 enabled routine" "t1 example" "t40 current-month" "t20 parent with live child" "t20.1 open child" \
	"t61 pending close ref:GH#601 declined:2026-08-06" "t62 lookup failed ref:GH#602 declined:2026-08-06"; do
	if grep -qF -- "$kept" "${REPO}/TODO.md"; then
		pass "keeps live or exempt row: ${kept}"
	else
		fail "keeps live or exempt row: ${kept}"
	fi
done

if grep -qF "t30 October task" "${REPO}/todo/done/2026-10.md" &&
	grep -qF "  - notes line kept with its parent" "${REPO}/todo/done/2026-10.md" &&
	grep -qF "t10 November task" "${REPO}/todo/done/2026-11.md" &&
	grep -qF "t60 declined idea" "${REPO}/todo/done/2026-08.md"; then
	pass "rows land verbatim in their completion-month files with notes"
else
	fail "rows land verbatim in their completion-month files with notes"
fi

if grep -qF "<!-- todo-archive: high-water=t60" "${REPO}/TODO.md"; then
	pass "records the archived high-water task ID in TODO.md"
else
	fail "records the archived high-water task ID in TODO.md"
fi

archive_sum=$(cat "${REPO}"/todo/done/*.md | git hash-object --stdin)
out=$(bash "$HELPER" archive --repo "$REPO" --before 2026-12 2>&1)
if [[ "$out" == *"TODO_ARCHIVE=unchanged moved=0"* ]] &&
	[[ "$(cat "${REPO}"/todo/done/*.md | git hash-object --stdin)" == "$archive_sum" ]]; then
	pass "second run is a no-op"
else
	fail "second run is a no-op" "$out"
fi

# Readers: the claim allocator's existence check and the issue-sync lookup.
# shellcheck source=../claim-task-id-counter-reconcile.sh
if (
	source "${SCRIPTS_DIR}/shared-constants.sh" >/dev/null 2>&1
	source "${SCRIPTS_DIR}/claim-task-id-counter-reconcile.sh" >/dev/null 2>&1
	declare -F _id_exists_in_todo >/dev/null || exit 2
	_id_exists_in_todo "30" "$REPO"
); then
	pass "claim allocator treats an archived ID as taken"
else
	fail "claim allocator treats an archived ID as taken"
fi

archived_line=$(
	source "${SCRIPTS_DIR}/shared-constants.sh" >/dev/null 2>&1
	source "${SCRIPTS_DIR}/issue-sync-lib-parse.sh" >/dev/null 2>&1
	_archived_todo_task_line_or_empty "t10" "${REPO}/TODO.md"
)
if [[ "$archived_line" == "- [x] t10 November task"* ]]; then
	pass "issue-sync lookup finds an archived task row"
else
	fail "issue-sync lookup finds an archived task row" "$archived_line"
fi

# verify-diff (GH#41658): the merge-pass verifier for archive handoff heads.
VREPO="${WORK}/vrepo"
build_verify_dir() {
	local dir="$1"
	rm -rf "$dir" "$VREPO"
	write_fixture "$VREPO" || return 1
	mkdir -p "${dir}/base/done" "${dir}/head/done" || return 1
	cp "${VREPO}/TODO.md" "${dir}/base/TODO.md" || return 1
	bash "$HELPER" archive --repo "$VREPO" --before 2026-12 >/dev/null 2>&1 || return 1
	cp "${VREPO}/TODO.md" "${dir}/head/TODO.md" || return 1
	cp "${VREPO}"/todo/done/*.md "${dir}/head/done/" || return 1
	printf 'todo/tasks/t30-brief.md\n' >"${dir}/deleted.txt"
	return 0
}
expect_verify() {
	local name="$1" dir="$2" want="$3" want_text="$4"
	local result="" rc=0
	result=$(bash "$HELPER" verify-diff --dir "$dir" 2>&1) || rc=$?
	if [[ "$rc" -eq "$want" && "$result" == *"$want_text"* ]]; then
		pass "$name"
	else
		fail "$name" "rc=${rc} ${result}"
	fi
	return 0
}

VD="${WORK}/vd"
build_verify_dir "$VD" || exit 1
expect_verify "verify-diff accepts a pure archive move with its brief delete" "$VD" 0 "TODO_ARCHIVE_VERIFY=ok"

printf -- '- [ ] t99 smuggled row\n' >>"${VD}/head/TODO.md"
expect_verify "verify-diff rejects an added TODO.md line" "$VD" 1 "reason=todo-line-added"

build_verify_dir "$VD" || exit 1
grep -vF "t10 November task" "${VD}/head/done/2026-11.md" >"${VD}/head/done/2026-11.new"
mv "${VD}/head/done/2026-11.new" "${VD}/head/done/2026-11.md"
expect_verify "verify-diff rejects a dropped row that no archive holds" "$VD" 1 "reason=rows-not-conserved"

build_verify_dir "$VD" || exit 1
printf 'README.md\n' >"${VD}/deleted.txt"
expect_verify "verify-diff rejects deleting a non-brief file" "$VD" 1 "reason=deleted-non-brief"

build_verify_dir "$VD" || exit 1
printf 'todo/tasks/t77-brief.md\n' >"${VD}/deleted.txt"
expect_verify "verify-diff rejects a brief the archive does not reference" "$VD" 1 "reason=brief-not-archived"

build_verify_dir "$VD" || exit 1
printf 'todo/tasks/t20-brief.md\n' >"${VD}/deleted.txt"
expect_verify "verify-diff rejects a brief of a task still in TODO.md" "$VD" 1 "reason=brief-not-archived"

build_verify_dir "$VD" || exit 1
printf 'extra edited line\n' >>"${VD}/head/done/2026-10.md"
expect_verify "verify-diff rejects extra lines smuggled into an archive" "$VD" 1 "reason=rows-not-conserved"

printf 'Results: %s passed, %s failed\n' "$PASSED" "$FAILED"
[[ "$FAILED" -eq 0 ]]
