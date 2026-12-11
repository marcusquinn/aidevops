#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2016 # source assertions intentionally match literal shell expressions

set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="$("${script_dir}/tests/pira-combined-source.sh")"
failures=0

assert_source() {
	local description="$1"
	local pattern="$2"
	if grep -qF "$pattern" "$target"; then
		printf 'PASS: %s\n' "$description"
	else
		printf 'FAIL: %s\n' "$description"
		failures=$((failures + 1))
	fi
	return 0
}

assert_source "trusted roadmap comment extractor exists" '_fetch_children_from_trusted_roadmap_comments()'
assert_source "extractor requires an explicit roadmap heading" 'Dispatch roadmap|Children|Child issues|Sub-tasks'
assert_source "extractor restricts comments to trusted associations" '.author_association == "OWNER"'
assert_source "reconciler includes trusted comment children" 'comment_nums=$(_fetch_children_from_trusted_roadmap_comments'
assert_source "unavailable comment evidence fails the union closed" 'comment_nums=$(_fetch_children_from_trusted_roadmap_comments "$slug" "$issue_num") || return 1'
assert_source "comment children participate in the union" '"$prose_nums" "$comment_nums"'

# Functional check (GH#42498): suffixed '## Children and related work' matches while '## Childrenless' does not.
# shellcheck source=/dev/null
source "${script_dir}/pulse-issue-reconcile-actions-parent.sh"
suffixed_out=$(_extract_children_section $'## Children and related work\n\n- #41529\n- #41530\n\n## Verification\n- #99999\n')
if printf '%s' "$suffixed_out" | grep -q '#41529' && ! printf '%s' "$suffixed_out" | grep -q '#99999'; then
	printf 'PASS: suffixed children heading extracts child refs and stops at next heading\n'
else
	printf 'FAIL: suffixed children heading extraction unexpected: %s\n' "$suffixed_out"
	failures=$((failures + 1))
fi
unrelated_out=$(_extract_children_section $'## Childrenless notes\n\n- #41529\n')
if [[ -z "$unrelated_out" ]]; then
	printf 'PASS: unrelated prefix heading does not match children section\n'
else
	printf 'FAIL: unrelated prefix heading matched unexpectedly: %s\n' "$unrelated_out"
	failures=$((failures + 1))
fi

if [[ "$failures" -gt 0 ]]; then
	exit 1
fi
exit 0
