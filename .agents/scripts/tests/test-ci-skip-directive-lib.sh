#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Tests for ci-skip-directive-lib.sh (GH#42966)
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
# shellcheck source=../ci-skip-directive-lib.sh
source "${SCRIPT_DIR}/ci-skip-directive-lib.sh"

fail=0
check() {
	local name="$1" want="$2" got="$3"
	if [[ "$want" == "$got" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s (want %s got %s)\n' "$name" "$want" "$got"
		fail=1
	fi
	return 0
}

d=$(mktemp -d) || exit 1
[[ -n "$d" && -d "$d" ]] || exit 1
trap 'rm -rf "$d"' EXIT
git -C "$d" init -q || exit 1
commit() {
	git -C "$d" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty "$@" || return 1
	return 0
}

commit -m "fix: x" -m "dropped inherited [skip ci] directives"
rc=0
ci_skip_directive_in_head_body HEAD "$d" || rc=$?
check "quoted body flagged" 0 "$rc"

commit -m "chore: sync [skip ci]"
rc=0
ci_skip_directive_in_head_body HEAD "$d" || rc=$?
check "subject bookkeeping exempt" 1 "$rc"
rc=0
ci_skip_directive_in_head HEAD "$d" || rc=$?
check "subject detected by full detector" 0 "$rc"

commit -m "fix: y" -m "skip-checks: true"
rc=0
ci_skip_directive_in_head_body HEAD "$d" || rc=$?
check "trailer flagged" 0 "$rc"

commit -m "fix: clean"
rc=0
ci_skip_directive_in_head HEAD "$d" || rc=$?
check "clean not flagged" 1 "$rc"

# GH#43691: planning-only direct commit skip directive set includes Render token
check "planning directives include [skip ci] and [skip render]" "[skip ci] [skip render]" "$CI_SKIP_PLANNING_DIRECTIVES"
check "append directives to bare subject" "chore: sync [skip ci] [skip render]" "$(ci_skip_append_planning_directives "chore: sync")"
check "append missing Render token without duplicating [skip ci]" "chore: sync [skip ci] [skip render]" "$(ci_skip_append_planning_directives "chore: sync [skip ci]")"
check "append directives idempotent" "chore: sync [skip ci] [skip render]" "$(ci_skip_append_planning_directives "chore: sync [skip ci] [skip render]")"
multiline_msg=$'chore: sync\n\nBody line'
expected_multiline=$'chore: sync [skip ci] [skip render]\n\nBody line'
check "append directives preserves commit body" "$expected_multiline" "$(ci_skip_append_planning_directives "$multiline_msg")"
rc=0
ci_skip_directive_in_text "feat: app change [skip render]" || rc=$?
check "Render token alone does not trigger GitHub CI-skip detector" 1 "$rc"

exit "$fail"
